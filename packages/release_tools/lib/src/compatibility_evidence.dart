import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:dartbrew/sdk_manifest.dart';
import 'package:path/path.dart' as p;

import 'conformance/bounded_file.dart';
import 'conformance/library_probes.dart';
import 'conformance/models.dart';
import 'conformance/public_api_inventory.dart';
import 'conformance/qualification.dart';
import 'conformance/status_file.dart';
import 'conformance/upstream_inventory.dart';
import 'fixture_receipt.dart';
import 'upstream.dart';

// Sorted, newline-separated public names from the pinned SDK's
// sdk/lib/libraries.json, across all targets. The release host may have
// only the three archives, without a producer checkout of Dart.
const _publicLibraryDigest =
    'c988d0a8676b6f8eddde57f7bf768b59caea8977ecf221abf9264dcf0d135858';

const _allowedRuntimeReports = {
  'azahar-aot': (ConformanceMode.aot, ConformanceEnvironment.azahar),
  'hardware-aot': (ConformanceMode.aot, ConformanceEnvironment.hardware),
  'hardware-jit': (ConformanceMode.jit, ConformanceEnvironment.hardware),
};

const _maxArchiveEntries = 100000;

String _digest(String text) => sha256.convert(utf8.encode(text)).toString();

/// Required evidence beyond checked archive digests and the feature matrix.
///
/// The checked-in release record embeds the compact `libraries` probe report,
/// the `compiler_checks` summaries (`il_aot` required, `negative_*` optional),
/// and the versioned device fixture receipt matrix. When [conformanceDirectory]
/// is supplied, full compressed compiler and optional runtime reports are
/// additionally verified against their recorded decompressed digests and
/// pinned upstream corpora.
Future<List<String>> compatibilityProblems({
  required JsonObject results,
  required Set<String> features,
  required Directory repository,
  required List<File> archives,
  required Pins pins,
  required String apiText,
  required String statusText,
  Directory? conformanceDirectory,
  Map<String, VerifiedArchive>? openedArchives,
}) async {
  final problems = <String>[];
  if (results['status'] != 'qualified') {
    problems.add('Dart compatibility qualification is incomplete');
  }
  final evidence = results['compatibility'];
  if (evidence is! JsonObject || evidence['schema'] != 1) {
    return [
      ...problems,
      'Missing compatibility evidence for the current release',
    ];
  }
  final api = PublicApiInventory.parse(apiText);
  final status = StatusFile.parse(statusText);
  final publicNames = api.libraries.map((e) => e.library).join('\n');
  if (api.dartVersion != pins.dartVersion ||
      api.dartRevision != pins.dartRevision ||
      _digest(publicNames) != _publicLibraryDigest ||
      evidence['api_sha256'] != normalizedTextDigest(apiText) ||
      evidence['status_sha256'] != normalizedTextDigest(statusText)) {
    problems.add(
      'Qualification uses a stale public API inventory or exception list',
    );
  }
  final sdkManifestDigests = <String>{
    if (results['hosts'] case final List<Object?> hosts)
      for (final host in hosts.whereType<JsonObject>())
        if (host['sdk_manifest_sha256'] case final String digest) digest,
  };
  final goldens = <String, List<String>>{};
  if (!features.containsAll(projectFixtures)) {
    problems.add('Missing project fixtures in the release inventory');
  }
  for (final name in features.difference(projectFixtures)) {
    goldens[name] = const LineSplitter().convert(
      await readBoundedTextFile(
        File(p.join(repository.path, 'test', 'expected', '$name.txt')),
      ),
    );
  }
  final seenRunIds = <String>{};
  problems.addAll(
    deviceEvidenceProblems(
      evidence,
      sdkManifestDigests,
      goldens: goldens,
      seenRunIds: seenRunIds,
    ),
  );
  if (results['features'] case final List<Object?> rows) {
    for (final row in rows.whereType<JsonObject>()) {
      if (row case {
        'name': 'hooks_sqlite',
        'results': {'azahar_aot': 'pass'},
      }) {
        problems.add('Azahar cannot qualify the Luma3DS runtime loader');
      }
    }
  }
  if (problems.isNotEmpty || archives.isEmpty) return problems;

  final manifests = <String, SdkManifest>{};
  for (final archive in archives) {
    final sdk = await _archiveManifest(
      archive,
      results,
      openedArchive: openedArchives?[archive.path],
    );
    if (manifests.containsKey(sdk.host)) {
      problems.add('Duplicate host SDK archive ${sdk.host}');
      continue;
    }
    manifests[sdk.host] = sdk;
  }
  final linux = manifests['linux-x64'];
  if (linux == null) {
    problems.add('Missing linux-x64 SDK manifest');
    return problems;
  }
  final platform = linux.files[linux.runtime.platform];
  final compilePlan = linux.files[linux.runtime.compilePlan];
  final compiler = linux.files[linux.tools[SdkTool.kernel]];
  final snapshot = linux.files[linux.tools[SdkTool.snapshot]];
  if (platform == null ||
      compilePlan == null ||
      compiler == null ||
      snapshot == null) {
    problems.add('Missing sealed runtime or compiler digest in linux-x64 SDK');
    return problems;
  }
  final linuxRuntimeFiles = _runtimeInputFiles(linux);
  final nativePrefix = '${linux.runtime.nativeSrc}/';
  if (!linuxRuntimeFiles.keys.any((path) => path.startsWith(nativePrefix))) {
    problems.add('Missing native_src files in linux-x64 SDK');
    return problems;
  }
  final devkitPro = results['devkitpro'];
  final expectedArm = devkitPro is JsonObject ? devkitPro['devkitARM'] : null;
  final expectedCtr = devkitPro is JsonObject ? devkitPro['libctru'] : null;
  for (final sdk in manifests.values) {
    final hostPlatform = sdk.files[sdk.runtime.platform];
    final hostPlan = sdk.files[sdk.runtime.compilePlan];
    if (sdk.runtime.sdkHead != evidence['sdk_head'] ||
        sdk.runtime.snapshotHash != linux.runtime.snapshotHash ||
        sdk.runtime.nativeSrc != linux.runtime.nativeSrc ||
        !_sameStrings(sdk.runtime.linkTemplate, linux.runtime.linkTemplate) ||
        !_sameStringMap(_runtimeInputFiles(sdk), linuxRuntimeFiles) ||
        hostPlatform != platform ||
        hostPlan != compilePlan ||
        sdk.runtime.aot.compatibility != linux.runtime.aot.compatibility ||
        sdk.runtime.jit.compatibility != linux.runtime.jit.compatibility ||
        sdk.runtime.devkitPro.devkitARM != expectedArm ||
        sdk.runtime.devkitPro.libctru != expectedCtr) {
      problems.add('Different runtime in the ${sdk.host} SDK');
    }
  }

  final libraries = evidence['libraries'];
  if (libraries is! JsonObject) {
    problems.add('Missing inline libraries probe report');
  } else {
    problems.addAll(
      libraryProblems(
        inventory: apiText,
        report: libraries,
        kernelSha256: compiler,
        platformSha256: platform,
      ).take(8),
    );
  }

  final compilerChecks = evidence['compiler_checks'];
  if (compilerChecks is! JsonObject) {
    problems.add('Missing compiler_checks summary');
    return problems;
  }
  final ilSummary = compilerChecks['il_aot'];
  problems.addAll(
    _ilSummaryProblems(
      ilSummary,
      kernelSha256: compiler,
      snapshotSha256: snapshot,
      platformSha256: platform,
    ),
  );
  for (final mode in ConformanceMode.values) {
    final key = 'negative_${mode.name}';
    if (compilerChecks.containsKey(key)) {
      problems.addAll(
        _negativeSummaryProblems(
          compilerChecks[key],
          mode: mode,
          kernelSha256: compiler,
          platformSha256: platform,
        ),
      );
    }
  }

  if (conformanceDirectory == null || problems.isNotEmpty) return problems;

  Future<JsonObject?> readReport(String stem, String expectedDigest) async {
    final name = '$stem.json.gz';
    final file = await _member(conformanceDirectory, name);
    final text = await readBoundedTextFile(
      file,
      compressed: true,
      maxBytes: 64 * 1024 * 1024,
    );
    if (_digest(text) != expectedDigest) {
      problems.add('Wrong digest for $name');
      return null;
    }
    final decoded = jsonDecode(text);
    if (decoded is! JsonObject) {
      throw FormatException('Expected JSON object in $name');
    }
    return decoded;
  }

  final ilExpected = ilSummary! as JsonObject;
  final aotInventory = await UpstreamInventory.read(
    await _member(conformanceDirectory, 'corpus-aot.json.gz'),
    ConformanceMode.aot,
  );
  UpstreamInventory? cachedJitInventory;
  Future<UpstreamInventory> jitInventory() async =>
      cachedJitInventory ??= await UpstreamInventory.read(
        await _member(conformanceDirectory, 'corpus-jit.json.gz'),
        ConformanceMode.jit,
      );

  final ilDigest = ilExpected['report_sha256']! as String;
  final ilReport = await readReport('il-aot', ilDigest);
  if (ilReport != null) {
    problems.addAll(
      ilProblems(
        cases: aotInventory.cases.values,
        report: ilReport,
        kernelSha256: compiler,
        snapshotSha256: snapshot,
        platformSha256: platform,
      ).take(8),
    );
    final computed = summarizeIlReport(ilReport, reportSha256: ilDigest);
    if (!_sameSummary(computed, ilExpected)) {
      problems.add('il-aot.json.gz does not match compiler_checks.il_aot');
    }
  }

  for (final mode in ConformanceMode.values) {
    final key = 'negative_${mode.name}';
    final negExpected = compilerChecks[key];
    if (negExpected is! JsonObject) continue;
    final corpus = mode == ConformanceMode.aot
        ? aotInventory
        : await jitInventory();
    final negDigest = negExpected['report_sha256']! as String;
    final negReport = await readReport('negative-${mode.name}', negDigest);
    if (negReport == null) continue;
    final computed = summarizeNegativeReport(
      negReport,
      reportSha256: negDigest,
    );
    if (!_sameSummary(computed, negExpected)) {
      problems.add(
        'negative-${mode.name}.json.gz does not match compiler_checks.$key',
      );
      continue;
    }
    problems.addAll(
      negativeReportProblems(
        cases: corpus.cases.values,
        mode: mode,
        report: negReport,
        kernelSha256: compiler,
        platformSha256: platform,
        allowMismatches: negExpected['mismatches'] != 0,
      ).take(8),
    );
  }

  final rawRuntime = evidence['runtime_reports'];
  if (rawRuntime != null) {
    if (rawRuntime is! JsonObject) {
      problems.add('Invalid runtime_reports map');
    } else {
      for (final entry in rawRuntime.entries) {
        final spec = _allowedRuntimeReports[entry.key];
        if (spec == null) {
          problems.add('Unexpected runtime report ${entry.key}');
          continue;
        }
        final (mode, environment) = spec;
        final expectedDigest = entry.value;
        if (!isDigest(expectedDigest)) {
          problems.add('Invalid digest for runtime report ${entry.key}');
          continue;
        }
        final corpus = mode == ConformanceMode.aot
            ? aotInventory
            : await jitInventory();
        final report = await readReport(entry.key, expectedDigest as String);
        if (report == null) continue;
        problems.addAll(
          runtimeProblems(
            cases: corpus.cases.values,
            status: status,
            mode: mode,
            environment: environment,
            report: report,
            sdkManifestDigests: sdkManifestDigests,
            seenRunIds: seenRunIds,
          ).take(8).map((problem) => '${entry.key} $problem'),
        );
      }
    }
  }
  return problems;
}

Map<String, String> _runtimeInputFiles(SdkManifest sdk) {
  final nativePrefix = '${sdk.runtime.nativeSrc}/';
  return {
    for (final entry in sdk.files.entries)
      if (entry.key.startsWith(nativePrefix) ||
          entry.key.startsWith('hook-sources/') ||
          entry.key.startsWith('packages/dartbrew_channels/'))
        entry.key: entry.value,
  };
}

bool _sameStrings(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _sameStringMap(Map<String, String> a, Map<String, String> b) {
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    if (b[entry.key] != entry.value) return false;
  }
  return true;
}

List<String> _ilSummaryProblems(
  Object? summary, {
  required String kernelSha256,
  required String snapshotSha256,
  required String platformSha256,
}) {
  if (summary is! JsonObject) {
    return ['Missing compiler_checks.il_aot summary'];
  }
  final passed = summary['passed'];
  final total = summary['total'];
  if (summary['mode'] != 'aot' ||
      summary['inventory_sha256'] != pinnedSuiteDigests[ConformanceMode.aot] ||
      summary['kernel_sha256'] != kernelSha256 ||
      summary['snapshot_sha256'] != snapshotSha256 ||
      summary['platform_sha256'] != platformSha256 ||
      !isDigest(summary['report_sha256']) ||
      passed is! int ||
      total is! int ||
      passed != pinnedIlCaseCount ||
      total != pinnedIlCaseCount) {
    return ['Invalid compiler_checks.il_aot summary'];
  }
  return const [];
}

List<String> _negativeSummaryProblems(
  Object? summary, {
  required ConformanceMode mode,
  required String kernelSha256,
  required String platformSha256,
}) {
  final key = 'compiler_checks.negative_${mode.name}';
  if (summary is! JsonObject) {
    return ['Invalid $key summary'];
  }
  final matched = summary['matched'];
  final excluded = summary['excluded'];
  final mismatches = summary['mismatches'];
  final total = summary['total'];
  if (summary['mode'] != mode.name ||
      summary['inventory_sha256'] != pinnedSuiteDigests[mode] ||
      summary['kernel_sha256'] != kernelSha256 ||
      summary['platform_sha256'] != platformSha256 ||
      !isDigest(summary['report_sha256']) ||
      matched is! int ||
      excluded is! int ||
      mismatches is! int ||
      total is! int ||
      matched < 0 ||
      excluded < 0 ||
      mismatches < 0 ||
      total <= 0 ||
      matched > total ||
      excluded > total - matched ||
      mismatches != total - matched - excluded) {
    return ['Invalid $key summary'];
  }
  return const [];
}

bool _sameSummary(JsonObject actual, JsonObject expected) {
  if (actual.length != expected.length) return false;
  for (final entry in actual.entries) {
    if (!expected.containsKey(entry.key) ||
        expected[entry.key] != entry.value) {
      return false;
    }
  }
  return true;
}

Future<File> _member(Directory directory, String name) async {
  final file = File(p.join(directory.path, name));
  if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw FormatException('Expected regular evidence file $name');
  }
  final root = await directory.resolveSymbolicLinks();
  final resolved = await file.resolveSymbolicLinks();
  if (!isWithinDirectory(root, resolved)) {
    throw FormatException('Evidence file escaped conformance directory: $name');
  }
  return File(resolved);
}

/// A regular archive opened once, with its SHA-256 verified over the same
/// [InputFileStream] handle that is later parsed for `sdk.json`.
final class VerifiedArchive {
  VerifiedArchive._(this._stream, this.sha256, this.name);

  final InputFileStream _stream;
  final String sha256;
  final String name;

  Future<void> close() => _stream.close();
}

/// Opens [file] once as a regular non-symlink file, computes its SHA-256
/// digest over the open handle, verifies the size stayed stable, and rewinds
/// to offset 0.
///
/// The caller owns calling [VerifiedArchive.close].
VerifiedArchive openVerifiedArchive(File file) {
  final name = p.basename(file.path);
  if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw FileSystemException('expected a regular archive file', name);
  }
  final stream = InputFileStream(file.path);
  try {
    final length = stream.totalLength;
    final digestSink = _DigestSink();
    final hasher = sha256.startChunkedConversion(digestSink);
    final buffer = Uint8List(65536);
    var totalRead = 0;
    while (true) {
      final count = stream.readInto(buffer, 0, buffer.length);
      if (count == 0) break;
      totalRead += count;
      if (totalRead > length) {
        throw FileSystemException('archive size changed while reading', name);
      }
      hasher.addSlice(buffer, 0, count, false);
    }
    if (totalRead != length || stream.readInto(buffer, 0, buffer.length) != 0) {
      throw FileSystemException('archive size changed while reading', name);
    }
    hasher.close();
    stream.reset();
    return VerifiedArchive._(stream, digestSink.value!.toString(), name);
  } catch (_) {
    stream.closeSync();
    rethrow;
  }
}

final class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

bool _hasUnicodePathExtraField(Uint8List? extraField) {
  if (extraField == null || extraField.isEmpty) return false;
  var offset = 0;
  while (offset < extraField.length) {
    if (extraField.length - offset < 4) return true;
    final id = extraField[offset] | (extraField[offset + 1] << 8);
    final size = extraField[offset + 2] | (extraField[offset + 3] << 8);
    offset += 4;
    if (size > extraField.length - offset || id == 0x7075) return true;
    offset += size;
  }
  return false;
}

/// Validates a ZIP entry path against a strict relative POSIX allowlist and
/// returns the path without a single optional trailing slash.
String _validateArchiveEntryName(String rawName, String archiveName) {
  if (rawName.isEmpty || rawName.length > 4096 || rawName.startsWith('/')) {
    throw FormatException('Unsafe ZIP entry path in $archiveName');
  }
  for (var i = 0; i < rawName.length; i++) {
    final c = rawName.codeUnitAt(i);
    if (c < 0x20 ||
        (c >= 0x7f && c <= 0x9f) ||
        c == 0x5c ||
        c == 0x3a ||
        c == 0xfffd) {
      throw FormatException('Unsafe ZIP entry path in $archiveName');
    }
  }
  final withoutTrailingSlash = rawName.endsWith('/')
      ? rawName.substring(0, rawName.length - 1)
      : rawName;
  if (withoutTrailingSlash.isEmpty || withoutTrailingSlash.endsWith('/')) {
    throw FormatException('Unsafe ZIP entry path in $archiveName');
  }
  for (final segment in withoutTrailingSlash.split('/')) {
    if (segment.isEmpty ||
        segment.length > 255 ||
        segment == '.' ||
        segment == '..' ||
        segment.endsWith('.') ||
        segment.endsWith(' ')) {
      throw FormatException('Unsafe ZIP entry path in $archiveName');
    }
  }
  return withoutTrailingSlash;
}

Future<SdkManifest> _archiveManifest(
  File file,
  JsonObject results, {
  VerifiedArchive? openedArchive,
}) async {
  final owned = openedArchive == null ? openVerifiedArchive(file) : null;
  final archive = openedArchive ?? owned!;
  final archiveName = archive.name;
  final input = archive._stream;
  try {
    input.reset();
    final expectedDir = p.basenameWithoutExtension(file.path);
    final expectedDirLower = expectedDir.toLowerCase();
    final expectedPath = '$expectedDir/sdk.json';
    final seenLowerPaths = <String>{};
    var entryCount = 0;
    final directory = ZipDirectory();
    ZipFileHeader? matched;
    for (final header in directory.headers(input, verify: true, files: false)) {
      if (++entryCount > _maxArchiveEntries) {
        throw FormatException('Too many ZIP entries in $archiveName');
      }
      if (_hasUnicodePathExtraField(header.extraField)) {
        throw FormatException(
          'Unsupported Unicode Path extra field in $archiveName',
        );
      }
      final rawName = header.filename;
      final canonicalNoSlash = _validateArchiveEntryName(rawName, archiveName);
      if (!seenLowerPaths.add(canonicalNoSlash.toLowerCase())) {
        throw FormatException(
          'Duplicate or colliding ZIP entry path in $archiveName',
        );
      }
      final extAttrs = header.externalFileAttributes;
      final fileMode = (extAttrs >> 16) & 0xf000;
      if ((extAttrs & 0x0400) != 0 ||
          (fileMode != 0 && fileMode != 0x8000 && fileMode != 0x4000)) {
        throw FormatException('Invalid ZIP entry type in $archiveName');
      }
      final isDirEntry =
          rawName.endsWith('/') ||
          fileMode == 0x4000 ||
          (fileMode == 0 && (extAttrs & 0x10) != 0);
      if (isDirEntry) {
        if (header.uncompressedSize != 0 ||
            (fileMode != 0 && fileMode != 0x4000)) {
          throw FormatException('Invalid ZIP directory entry in $archiveName');
        }
      } else if ((extAttrs & 0x10) != 0 ||
          (fileMode != 0 && fileMode != 0x8000)) {
        throw FormatException('Invalid ZIP file entry in $archiveName');
      }
      if (rawName == expectedPath) {
        if (isDirEntry ||
            matched != null ||
            (header.generalPurposeBitFlag & 0x2041) != 0 ||
            (header.compressionMethod != 0 && header.compressionMethod != 8) ||
            header.uncompressedSize < 0 ||
            header.uncompressedSize > defaultMaxTextFileBytes ||
            header.compressedSize < 0 ||
            header.compressedSize > defaultMaxTextFileBytes + 4096) {
          throw FormatException('Invalid SDK manifest entry in $archiveName');
        }
        matched = header;
      } else if (canonicalNoSlash.toLowerCase() == expectedDirLower) {
        final canonicalDir =
            rawName == '$expectedDir/' ||
            (rawName == expectedDir && (extAttrs & 0x10) != 0 && fileMode == 0);
        if (!isDirEntry || !canonicalDir) {
          throw FormatException(
            'Invalid SDK manifest directory entry in $archiveName',
          );
        }
      }
    }
    if (matched == null) {
      throw FormatException('Missing SDK manifest in $archiveName');
    }
    if (matched.localHeaderOffset < 0 ||
        matched.localHeaderOffset >= directory.centralDirectoryOffset) {
      throw FormatException('Invalid local ZIP header in $archiveName');
    }
    final fileBytes = input.subset(
      position: 0,
      length: directory.centralDirectoryOffset,
    );
    fileBytes.setPosition(matched.localHeaderOffset);
    final zipFile = ZipFile(matched)..read(fileBytes, verify: true);
    final expectedMethod = matched.compressionMethod == 0
        ? CompressionType.none
        : CompressionType.deflate;
    if ((zipFile.flags & 0x2041) != 0 ||
        zipFile.unsupportedMethod != null ||
        zipFile.compressionMethod != expectedMethod ||
        _hasUnicodePathExtraField(zipFile.extraField) ||
        zipFile.uncompressedSize < 0 ||
        zipFile.uncompressedSize > defaultMaxTextFileBytes) {
      throw FormatException('Invalid SDK manifest in $archiveName');
    }
    zipFile
      ..verify = true
      ..throwOnError = true;
    final bounded = _BoundedOutputStream(
      maxBytes: defaultMaxTextFileBytes,
      archiveName: archiveName,
    );
    zipFile.decompress(bounded);
    final bytes = bounded.getBytes();
    final hostRecords = (results['hosts']! as List<Object?>)
        .cast<JsonObject>()
        .where((r) => r['sdk_archive'] == archiveName)
        .toList();
    if (hostRecords.length != 1) {
      throw FormatException('Missing unique host record for $archiveName');
    }
    final record = hostRecords.single;
    if (record['sdk_manifest_sha256'] != sha256.convert(bytes).toString()) {
      throw FormatException('Unqualified SDK manifest in $archiveName');
    }
    final data = jsonDecode(utf8.decode(bytes));
    if (data is! JsonObject) {
      throw FormatException(
        'SDK manifest must be a JSON object in $archiveName',
      );
    }
    final sdk = SdkManifest.fromJson(data);
    if (sdk.host != record['host'] || data['version'] != results['version']) {
      throw FormatException('Unqualified SDK manifest in $archiveName');
    }
    return sdk;
  } finally {
    await owned?.close();
  }
}

final class _BoundedOutputStream extends OutputStream {
  _BoundedOutputStream({required this.maxBytes, required this.archiveName})
    : _inner = OutputMemoryStream(),
      super(byteOrder: ByteOrder.littleEndian);

  final int maxBytes;
  final String archiveName;
  final OutputMemoryStream _inner;

  void _ensureRoom(int additional) {
    if (additional < 0 || _inner.length + additional > maxBytes) {
      throw FormatException('SDK manifest exceeds size limit in $archiveName');
    }
  }

  @override
  int get length => _inner.length;

  @override
  void clear() => _inner.clear();

  @override
  void flush() => _inner.flush();

  @override
  void reserve(int total) {
    if (total < 0 || total > maxBytes) {
      throw FormatException('SDK manifest exceeds size limit in $archiveName');
    }
    _inner.reserve(total);
  }

  @override
  void writeByte(int value) {
    _ensureRoom(1);
    _inner.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    _ensureRoom(length ?? bytes.length);
    _inner.writeBytes(bytes, length: length);
  }

  @override
  void writeRange(Uint8List bytes, int start, int end) {
    _ensureRoom(end - start);
    _inner.writeRange(bytes, start, end);
  }

  @override
  void writeStream(InputStream stream) {
    _ensureRoom(stream.length);
    _inner.writeStream(stream);
  }

  @override
  Uint8List subset(int start, [int? end]) => _inner.subset(start, end);
}

/// Each feature row must be backed by distinct runs of the named executable.
/// Inputs are the merged result of qualify_fixtures for each environment.
List<String> deviceEvidenceProblems(
  JsonObject evidence,
  Set<String> sdkManifestDigests, {
  required Map<String, List<String>> goldens,
  Set<String>? seenRunIds,
}) {
  final problems = <String>[];
  final ids = seenRunIds ?? <String>{};
  for (final environment in QualificationEnvironment.values) {
    final key = environment.key;
    final console = environment != QualificationEnvironment.azaharAot;
    final jit = environment == QualificationEnvironment.consoleJit;
    final details = evidence[key];
    if (details is! JsonObject ||
        details['environment'] != key ||
        details['fixtures'] is! JsonObject ||
        !sdkManifestDigests.contains(details['sdk_manifest_sha256']) ||
        !isDigest(details['sdk_manifest_sha256'])) {
      problems.add('Missing $key fixture receipts or matching SDK manifest');
      continue;
    }
    final rows = details['fixtures']! as JsonObject;
    final required = {
      ...goldens.keys,
      ...projectFixtures,
      if (console) ...['resource_probe', 'scheduling_probe'],
      if (jit) 'kernel_uri',
    };
    for (final id in rows.keys.where((id) => !required.contains(id))) {
      problems.add('Unexpected $key fixture receipt for $id');
    }
    for (final name in required) {
      final label = '$key/$name';
      final row = rows[name];
      if (!console && name == 'hooks_sqlite') {
        if (row case {
          'result': 'not_applicable',
          'reason': final String reason,
        } when reason.trim().isNotEmpty) {
          continue;
        }
        problems.add('Missing $label runtime loader explanation');
        continue;
      }
      if (row is! JsonObject ||
          row['result'] != 'pass' ||
          row['runs'] is! JsonObject) {
        problems.add('Missing passing $label fixture receipt');
        continue;
      }
      final runs = row['runs']! as JsonObject;
      JsonObject checkRun(
        String route, {
        int? tests,
        bool missingFile = false,
        List<String>? output,
      }) {
        final result = runs[route];
        final isTest = tests != null;
        final expectedExit = name == 'exit_code' ? 3 : 0;
        final testExit = missingFile ? 1 : 0;
        if (result is! JsonObject ||
            result['schema'] != 2 ||
            !isRunId(result['run_id']) ||
            !ids.add(result['run_id']! as String) ||
            result['sdk_manifest_sha256'] != details['sdk_manifest_sha256'] ||
            result['environment'] != (console ? 'hardware' : 'azahar') ||
            result['mode'] != (jit ? 'jit' : 'aot') ||
            !isDigest(result['build_id']) ||
            !isDigest(result['artifact_sha256']) ||
            result['reason'] != null ||
            result['cleanup'] != 'pass' ||
            result['outcome'] != (expectedExit == 0 ? 'pass' : 'fail') ||
            (result['exit_code'] ?? 0) != expectedExit ||
            result['command_exit'] != (isTest ? testExit : expectedExit) ||
            result['fixture'] != (isTest ? '$name-test' : name) ||
            (output != null &&
                jsonEncode(result['stdout']) != jsonEncode(output))) {
          problems.add('Invalid run or output for $label/$route');
          return const {};
        }
        if (isTest &&
            (result['test_exit_code'] != testExit ||
                result['tests_skipped'] != 0 ||
                result['tests_failed'] != testExit ||
                result['tests_passed'] != tests)) {
          problems.add('Incomplete test results for $label/$route');
        }
        return result;
      }

      switch (name) {
        case 'package_entry':
          final compile = runs['compile_sha256'];
          if (!isDigest(compile)) {
            problems.add('Missing $label compiler digest');
          }
          for (final entry in argumentVariants.entries) {
            final run = checkRun(entry.key, output: packageOutput(entry.value));
            if (run['artifact_sha256'] != compile) {
              problems.add('Compile and ${entry.key} differ for $label');
            }
          }
          final test = checkRun('test', tests: 2);
          if (test['artifact_sha256'] == compile) {
            problems.add('Missing distinct test build for $label');
          }
        case 'standard_input':
          checkRun('program', output: terminalOutput);
          checkRun('test', tests: 1);
        case 'dartbrew_test':
          checkRun('test', tests: 2);
        case 'created_project_test':
          final good = checkRun('template', tests: 3);
          final bad = checkRun('missing_file', tests: 0, missingFile: true);
          if (good['artifact_sha256'] == bad['artifact_sha256'] ||
              !reportsMissingFile(bad['errors'])) {
            problems.add('Missing ordinary file error for $label');
          }
        case 'network_stack':
          checkRun('network', output: networkOutput);
        case 'hooks_sqlite':
          checkRun('sqlite', output: sqliteOutput);
        case 'kernel_uri':
          checkRun('kernel', output: kernelOutput);
        case 'snake':
          final test = checkRun('test', tests: 2);
          if (test['test_path'] != snakeTestPath ||
              test['entry_point'] != snakeEntryPoint(console: console) ||
              test['test_source_sha256'] != snakeIoSha256) {
            problems.add('Original snake test source differs for $label');
          }
        case 'scheduling_probe':
          final probe = checkRun('probe');
          if (!measuredScheduling(probe['stdout'])) {
            problems.add('Missing or out-of-bounds scheduling data for $label');
          }
        case 'resource_probe':
          final probe = checkRun('probe');
          if (!measuredLimits(probe['stdout'])) {
            problems.add('Missing measured limits and recovery for $label');
          }
        default:
          final run = checkRun(
            'program',
            output: goldenOutput(name, goldens[name]!, console: console),
          );
          if (name == 'platform' &&
              jsonEncode(run['stderr']) != '["stderr line"]') {
            problems.add('Missing stderr evidence for $label');
          }
      }
    }
  }
  return problems;
}

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartbrew/native_build.dart' show fileDigest;
import 'package:path/path.dart' as p;

import 'conformance/bounded_file.dart';
import 'conformance/public_api_inventory.dart';
import 'host.dart';
import 'upstream.dart';

/// Where a release is qualified; every feature needs a result for each.
enum QualificationEnvironment {
  consoleAot('console_aot'),
  consoleJit('console_jit'),
  azaharAot('azahar_aot');

  /// The environment's key in a feature's `results`.
  final String key;

  const QualificationEnvironment(this.key);
}

/// The fields of `results.json`'s `devkitpro` object, each naming the
/// version the release was qualified with.
const devkitProVersionFields = ['devkitARM', 'libctru'];

/// The file name of the SDK archive for [host] at [version].
String sdkArchiveName(String version, Host host) =>
    'dartbrew-$version-${host.id}.zip';

/// A release that its qualification results do not cover; [problems] names
/// each archive, host record, devkitPro field or feature that failed.
final class ReleaseRefused implements Exception {
  final List<String> problems;

  const ReleaseRefused(this.problems);

  @override
  String toString() =>
      problems.map((problem) => 'refusing to publish: $problem').join('\n');
}

/// Checks that every archive in [archives] was qualified for [version] by
/// the `results.json` at [results], and returns the archives' file names.
///
/// [version] defaults to the version in `release/preview.json`. When
/// [apiInventoryCheck] is supplied, verifies that the pinned public API
/// inventory matches `toolchain/versions.json`. Throws [ReleaseRefused] listing
/// every problem found.
Future<List<String>> checkRelease({
  required File results,
  required List<File> archives,
  String? version,
  ({PublicApiInventory inventory, Pins pins})? apiInventoryCheck,
}) async {
  final Object? document;
  try {
    document = jsonDecode(await readBoundedTextFile(results));
  } on FormatException catch (error) {
    throw ReleaseRefused([
      'invalid qualification results JSON: ${error.message}',
    ]);
  }
  if (document is! Map<String, Object?>) {
    throw const ReleaseRefused(['qualification results must be a JSON object']);
  }
  final digests = [
    for (final archive in archives)
      (name: p.basename(archive.path), sha256: await fileDigest(archive)),
  ];
  final problems = releaseProblems(
    document,
    version: version ?? await previewVersion(),
    archives: digests,
    apiInventoryCheck: apiInventoryCheck,
  );
  if (problems.isNotEmpty) throw ReleaseRefused(problems);
  return [for (final archive in digests) archive.name];
}

/// The root of the repository this package is in.
Future<String> repositoryRoot() async {
  final library = await Isolate.resolvePackageUri(
    Uri.parse('package:release_tools/'),
  );
  return p.normalize(p.join(library!.toFilePath(), '..', '..', '..'));
}

/// The pinned public Dart API inventory, `test/conformance/public_api_inventory.json`.
Future<File> publicApiInventoryFile() async => File(
  p.join(
    await repositoryRoot(),
    'test',
    'conformance',
    'public_api_inventory.json',
  ),
);

/// The pin table, `toolchain/versions.json`.
Future<File> pinTable() async =>
    File(p.join(await repositoryRoot(), 'toolchain', 'versions.json'));

/// The version being released, from `release/preview.json`.
Future<String> previewVersion() async {
  final preview =
      jsonDecode(
            await File(
              p.join(await repositoryRoot(), 'release', 'preview.json'),
            ).readAsString(),
          )
          as Map<String, Object?>;
  return preview['version']! as String;
}

/// The upstream report for the pins in [versions], for printing after a
/// release check; never fails the release, so an unreadable upstream
/// becomes a line saying so.
Future<List<String>> upstreamReportLines(File versions, FetchJson fetch) async {
  try {
    final report = await checkUpstream(
      Pins.parse(await versions.readAsString()),
      fetch,
    );
    return report.lines;
  } on UpstreamUnavailable catch (error) {
    return ['upstream: check unavailable ($error)'];
  }
}

/// Every reason the qualification [results] do not cover [archives] at
/// [version]; empty when the release may be published.
List<String> releaseProblems(
  Map<String, Object?> results, {
  required String version,
  required List<({String name, String sha256})> archives,
  ({PublicApiInventory inventory, Pins pins})? apiInventoryCheck,
}) {
  final problems = <String>[];
  if (apiInventoryCheck != null) {
    problems.addAll(
      apiInventoryCheck.inventory.validateAgainstPin(
        expectedDartVersion: apiInventoryCheck.pins.dartVersion,
        expectedDartRevision: apiInventoryCheck.pins.dartRevision,
      ),
    );
  }
  if (results['version'] != version) {
    problems.add(
      'qualification results are for ${results['version']}, not $version',
    );
  }

  final devkitPro = results['devkitpro'];
  for (final field in devkitProVersionFields) {
    final recorded = devkitPro is Map<String, Object?>
        ? devkitPro[field]
        : null;
    if (recorded is! String || recorded.trim().isEmpty) {
      problems.add('qualification results have no devkitpro.$field version');
    }
  }

  final records = <String, Map<String, Object?>>{};
  final rawHosts = results['hosts'];
  if (rawHosts != null && rawHosts is! List<Object?>) {
    problems.add('qualification results hosts must be a list');
  }
  for (final record in rawHosts is List<Object?> ? rawHosts : const []) {
    if (record is! Map<String, Object?>) {
      problems.add('qualification host record must be a JSON object');
      continue;
    }
    final id = record['host'];
    final host = id is String ? Host.byId(id) : null;
    if (host == null) {
      problems.add(
        'qualification results record unsupported host $id '
        '(supported: ${Host.values.map((host) => host.id).join(', ')})',
      );
      continue;
    }
    final archive = sdkArchiveName(version, host);
    if (record['sdk_archive'] != archive) {
      problems.add(
        'the ${host.id} record names ${record['sdk_archive']}, not $archive',
      );
    }
    if (records.containsKey(archive)) {
      problems.add('duplicate qualification record for host ${host.id}');
    }
    records[archive] = record;
    if (record['result'] != 'pass') {
      problems.add('$archive did not pass qualification');
    }
  }
  for (final host in Host.values) {
    if (!records.containsKey(sdkArchiveName(version, host))) {
      problems.add('qualification results have no record for host ${host.id}');
    }
  }

  if (archives.isEmpty) problems.add('no archives given');
  final supplied = <String>{};
  for (final (:name, :sha256) in archives) {
    if (!supplied.add(name)) problems.add('duplicate archive $name');
    final record = records[name];
    if (record == null) {
      problems.add('$name has no qualification record for $version');
    } else if (record['sdk_sha256'] != sha256) {
      problems.add('$name differs from the qualified bytes');
    }
  }

  for (final host in Host.values) {
    final name = sdkArchiveName(version, host);
    if (!supplied.contains(name)) problems.add('missing archive $name');
  }

  switch (results['features']) {
    case final List<Object?> features when features.isNotEmpty:
      final seenFeatures = <String>{};
      for (final feature in features) {
        if (feature is! Map<String, Object?>) {
          problems.add('qualification feature record must be a JSON object');
          continue;
        }
        final rawName = feature['name'];
        if (rawName is! String || rawName.trim().isEmpty) {
          problems.add(
            'qualification feature record must have a non-empty string name',
          );
          continue;
        }
        final name = rawName.trim();
        if (!seenFeatures.add(name)) {
          problems.add('duplicate qualification feature $name');
          continue;
        }
        problems.addAll(_featureProblems(name, feature));
      }
    default:
      problems.add('qualification results have no features');
  }
  return problems;
}

List<String> _featureProblems(String name, Map<String, Object?> feature) {
  final rawOutcomes = feature['results'];
  final outcomes = rawOutcomes is Map<String, Object?>
      ? rawOutcomes
      : const <String, Object?>{};
  return [
    for (final environment in QualificationEnvironment.values)
      if (!_isQualified(name, environment, outcomes[environment.key]))
        'feature $name did not pass on ${environment.key}: '
            '${jsonEncode(outcomes[environment.key])}',
  ];
}

bool _isQualified(
  Object? feature,
  QualificationEnvironment environment,
  Object? outcome,
) => switch (outcome) {
  'pass' => true,
  {'result': 'not_applicable', 'reason': final String reason} =>
    environment == QualificationEnvironment.azaharAot &&
        const {
          'runtime loader',
          'ffi callbacks',
          'jit-only',
        }.contains(feature) &&
        reason.trim().isNotEmpty,
  _ => false,
};

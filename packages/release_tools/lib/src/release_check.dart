import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import 'compatibility_evidence.dart';
import 'conformance/bounded_file.dart';
import 'conformance/public_api_inventory.dart';
import 'fixture_receipt.dart' show QualificationEnvironment;
import 'host.dart';
import 'upstream.dart';

export 'fixture_receipt.dart' show QualificationEnvironment;

// Earlier records used a free-form list. Only these named historical
// versions can bypass the versioned feature matrix.
const _legacyVersions = {'0.1.0-preview.4', '0.1.0-preview.5'};

/// The checked-in contract for one release. No path comes from results.json.
final class FeatureInventory {
  final String version;
  final Set<String> features;

  FeatureInventory._(this.version, Set<String> features)
    : features = Set.unmodifiable(features);

  factory FeatureInventory.parse(String text, {required String version}) {
    final document = jsonDecode(text);
    if (document is! Map<String, Object?> ||
        document.length != 2 ||
        document['version'] != version ||
        document['features'] is! List<Object?>) {
      throw FormatException('Expected version $version and a features list');
    }
    final ids = <String>{};
    for (final id in document['features']! as List<Object?>) {
      if (id is! String || !RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(id)) {
        throw FormatException('Invalid feature ID: $id');
      }
      if (!ids.add(id)) throw FormatException('Duplicate feature ID: $id');
    }
    if (ids.isEmpty) throw const FormatException('Empty feature inventory');
    return FeatureInventory._(version, ids);
  }

  static Future<FeatureInventory> load(
    String version, {
    Directory? repository,
  }) async {
    if (!RegExp(
      r'^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?$',
    ).hasMatch(version)) {
      throw FormatException('Invalid qualification version: $version');
    }
    final root = repository?.path ?? await repositoryRoot();
    final file = File(
      p.join(root, 'release', 'qualification', '$version.json'),
    );
    return FeatureInventory.parse(
      await readBoundedTextFile(file),
      version: version,
    );
  }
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
/// [version] defaults to the version in `release/preview.json`. Only named
/// historical versions (`0.1.0-preview.4`, `0.1.0-preview.5`) may skip
/// `release/qualification/<version>.json` and compatibility evidence. When
/// [conformanceDirectory] is supplied, full compressed compiler/runtime
/// reports are also checked against the recorded digests and corpus pins.
/// Throws [ReleaseRefused] listing every problem found.
Future<List<String>> checkRelease({
  required File results,
  required List<File> archives,
  String? version,
  Directory? repository,
  Directory? conformanceDirectory,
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
  final digests = <({String name, String sha256})>[];
  final openedArchives = <String, VerifiedArchive>{};
  final digestsByPath = <String, String>{};
  try {
    for (final archive in archives) {
      final existing = digestsByPath[archive.path];
      if (existing != null) {
        digests.add((name: p.basename(archive.path), sha256: existing));
        continue;
      }
      final VerifiedArchive opened;
      try {
        opened = openVerifiedArchive(archive);
      } on FileSystemException catch (error) {
        throw ReleaseRefused(['${error.message}: ${p.basename(archive.path)}']);
      }
      openedArchives[archive.path] = opened;
      digestsByPath[archive.path] = opened.sha256;
      digests.add((name: p.basename(archive.path), sha256: opened.sha256));
    }
    final repo = repository ?? Directory(await repositoryRoot());
    final selected = version ?? await previewVersion(repository: repo);
    final isLegacy = _legacyVersions.contains(selected);
    FeatureInventory? inventory;
    if (!isLegacy) {
      try {
        inventory = await FeatureInventory.load(selected, repository: repo);
      } on FileSystemException catch (error) {
        throw ReleaseRefused([
          'Unreadable feature inventory for $selected: $error',
        ]);
      } on FormatException catch (error) {
        throw ReleaseRefused([
          'Invalid feature inventory for $selected: ${error.message}',
        ]);
      }
    }
    final Pins? loadedPins;
    final PublicApiInventory? loadedApi;
    final String? loadedApiText;
    final String? loadedStatusText;
    if (!isLegacy || apiInventoryCheck == null) {
      try {
        loadedPins =
            apiInventoryCheck?.pins ??
            Pins.parse(
              await readBoundedTextFile(await pinTable(repository: repo)),
            );
        loadedApiText = await readBoundedTextFile(
          await publicApiInventoryFile(repository: repo),
        );
        loadedApi =
            apiInventoryCheck?.inventory ??
            PublicApiInventory.parse(loadedApiText);
        loadedStatusText = isLegacy
            ? null
            : await readBoundedTextFile(
                File(p.join(repo.path, 'test', 'conformance', 'ctr.status')),
              );
      } on FileSystemException catch (error) {
        throw ReleaseRefused(['Unreadable release metadata: $error']);
      } on FormatException catch (error) {
        throw ReleaseRefused(['Invalid release metadata: ${error.message}']);
      }
    } else {
      loadedPins = apiInventoryCheck.pins;
      loadedApi = apiInventoryCheck.inventory;
      loadedApiText = null;
      loadedStatusText = null;
    }
    final effectiveApiCheck = (inventory: loadedApi, pins: loadedPins);
    final problems = releaseProblems(
      document,
      inventory: inventory,
      version: selected,
      archives: digests,
      apiInventoryCheck: effectiveApiCheck,
    );
    if (inventory != null) {
      try {
        problems.addAll(
          await compatibilityProblems(
            features: inventory.features,
            results: document,
            repository: repo,
            archives: problems.isEmpty ? archives : const [],
            pins: loadedPins,
            apiText: loadedApiText!,
            statusText: loadedStatusText!,
            conformanceDirectory: conformanceDirectory,
            openedArchives: openedArchives,
          ),
        );
      } on Object catch (error) {
        problems.add('Invalid compatibility evidence: $error');
      }
    }
    if (problems.isNotEmpty) throw ReleaseRefused(problems);
    return [for (final archive in digests) archive.name];
  } finally {
    for (final archive in openedArchives.values) {
      await archive.close();
    }
  }
}

/// The root of the repository this package is in.
Future<String> repositoryRoot() async {
  final library = await Isolate.resolvePackageUri(
    Uri.parse('package:release_tools/'),
  );
  return p.normalize(p.join(library!.toFilePath(), '..', '..', '..'));
}

/// The pinned public Dart API inventory, `test/conformance/public_api_inventory.json`.
Future<File> publicApiInventoryFile({Directory? repository}) async => File(
  p.join(
    repository?.path ?? await repositoryRoot(),
    'test',
    'conformance',
    'public_api_inventory.json',
  ),
);

/// The pin table, `toolchain/versions.json`.
Future<File> pinTable({Directory? repository}) async => File(
  p.join(
    repository?.path ?? await repositoryRoot(),
    'toolchain',
    'versions.json',
  ),
);

/// The version being released, from `release/preview.json`.
Future<String> previewVersion({Directory? repository}) async {
  final root = repository?.path ?? await repositoryRoot();
  final preview =
      jsonDecode(
            await File(p.join(root, 'release', 'preview.json')).readAsString(),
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
  required FeatureInventory? inventory,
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

  if (inventory == null && !_legacyVersions.contains(version)) {
    problems.add('Missing feature inventory for $version');
  } else if (inventory != null && inventory.version != version) {
    problems.add('Feature inventory is for ${inventory.version}, not $version');
  }
  final seenFeatures = <String>{};
  final outcomes = <String, Map<String, Object?>>{};
  switch (results['features']) {
    case final List<Object?> features when features.isNotEmpty:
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
        if (inventory != null && rawName != name) {
          problems.add(
            'Malformed qualification feature ID: ${jsonEncode(rawName)}',
          );
          continue;
        }
        if (!seenFeatures.add(name)) {
          problems.add('duplicate qualification feature $name');
          continue;
        }
        outcomes[name] = feature;
      }
    default:
      problems.add('qualification results have no features');
  }
  if (inventory != null) {
    final missing = inventory.features.difference(seenFeatures);
    if (missing.isNotEmpty) {
      problems.add(
        'Missing device fixtures: ${(missing.toList()..sort()).join(', ')}',
      );
    }
    for (final id in seenFeatures.difference(inventory.features)) {
      problems.add('Unexpected qualification feature $id');
    }
  }
  for (final MapEntry(:key, :value) in outcomes.entries) {
    problems.addAll(_featureProblems(key, value, legacy: inventory == null));
  }
  return problems;
}

List<String> _featureProblems(
  String name,
  Map<String, Object?> feature, {
  required bool legacy,
}) {
  final rawOutcomes = feature['results'];
  final outcomes = rawOutcomes is Map<String, Object?>
      ? rawOutcomes
      : const <String, Object?>{};
  return [
    if (!legacy)
      for (final key in outcomes.keys)
        if (!QualificationEnvironment.values.any((e) => e.key == key))
          'Unexpected qualification environment $key for $name',
    for (final environment in QualificationEnvironment.values)
      if (!_isQualified(
        name,
        environment,
        outcomes[environment.key],
        legacy: legacy,
      ))
        'feature $name did not pass on ${environment.key}: '
            '${jsonEncode(outcomes[environment.key])}',
  ];
}

bool _isQualified(
  Object? feature,
  QualificationEnvironment environment,
  Object? outcome, {
  required bool legacy,
}) => switch (outcome) {
  'pass' => true,
  {'result': 'not_applicable', 'reason': final String reason} =>
    environment == QualificationEnvironment.azaharAot &&
        (feature == 'hooks_sqlite' ||
            legacy &&
                const {
                  'runtime loader',
                  'ffi callbacks',
                  'jit-only',
                }.contains(feature)) &&
        reason.trim().isNotEmpty,
  _ => false,
};

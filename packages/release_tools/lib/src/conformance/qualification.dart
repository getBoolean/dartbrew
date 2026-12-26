import 'dart:convert';
import 'dart:io';

import 'models.dart';
import 'platform_fixtures.dart' show batchProfile;
import 'status_file.dart';
import 'upstream_inventory.dart';

final _digestPattern = RegExp(r'^[0-9a-f]{64}$');
final _runIdPattern = RegExp(r'^[0-9a-f]{32}$');

/// Check the identities, expectations and batch boundaries independently of
/// the producer's summary. A successful device run must account for exactly
/// the cases announced in its terminal event.
List<String> runtimeProblems({
  required Iterable<UpstreamCase> cases,
  required StatusFile status,
  required ConformanceMode mode,
  required ConformanceEnvironment environment,
  required JsonObject report,
  required Set<String> sdkManifestDigests,
  Set<String>? seenRunIds,
}) {
  final problems = <String>[];
  final entries = {
    for (final test in cases)
      if (test.kind != 'compileError') test.id: test,
  };
  final shard = report['shard'];
  if (report['schema'] != ConformanceReport.schemaVersion ||
      report['inventorySha256'] != pinnedSuiteDigests[mode] ||
      report['mode'] != mode.name ||
      report['environment'] != environment.name ||
      shard is! JsonObject ||
      shard['index'] != 1 ||
      shard['count'] != 1) {
    problems.add(
      'Wrong runtime inventory, mode, environment or incomplete shard',
    );
  }
  if (report['suites'] case final List<Object?> suites) {
    problems.addAll(reconcileIds(requiredSuites, suites.cast<String>()));
  } else {
    problems.add('Missing required suite list');
  }
  final stale = status.findStaleRules(
    discoveredTestIds: [
      ...entries.keys,
      for (final test in entries.values) ...test.fixtureSelectors,
    ],
    mode: mode,
    environment: environment,
  );
  if (stale.isNotEmpty ||
      report['stale_rules'] is! List<Object?> ||
      (report['stale_rules']! as List<Object?>).isNotEmpty) {
    problems.add(
      'Stale or missing status rules: ${stale.map((r) => r.pattern).take(5).join(', ')}',
    );
  }
  final outcomes = (report['outcomes']! as List<Object?>).cast<JsonObject>();
  problems.addAll(
    reconcileIds(entries.keys, outcomes.map((r) => r['id']! as String)),
  );
  final batches =
      <String, ({String digest, String sdk, int count, String options})>{};
  final sizes = <String, int>{};
  var skipped = 0;
  var passed = 0;
  var failures = 0;
  for (final row in outcomes) {
    final test = entries[row['id']];
    if (test == null) continue;
    final rule = status.match(
      test.id,
      mode: mode,
      environment: environment,
      fixtures: test.fixtureSelectors,
    );
    final profile = test.asRuntimeTest(Directory.current);
    final upstream = test.upstreamExclusion;
    final shouldSkip = rule?.expectsSkip == true || upstream != null;
    final expected =
        rule?.expectedOutcomes ??
        [
          if (shouldSkip)
            ExpectedOutcome.skip
          else if (test.kind == 'runtimeError')
            ExpectedOutcome.runtimeError
          else
            ExpectedOutcome.pass,
        ];
    final actual = row['actual'] is String
        ? ActualOutcome.tryParse(row['actual']! as String)
        : null;
    final category =
        rule?.r19Category ?? (upstream == null ? null : R19Category.outOfScope);
    final disposition = rule?.expectsSkip == true
        ? TestDisposition.statusSkipped
        : profile.disposition;
    if (row['suite'] != test.suite ||
        row['matched'] != true ||
        actual == null ||
        !expected.any(actual.matches) ||
        row['rule'] != rule?.pattern ||
        row['category'] != category?.wireName ||
        row['reason'] != (rule?.comment ?? profile.dispositionReason) ||
        row['disposition'] != disposition.wireName ||
        jsonEncode(row['expected']) !=
            jsonEncode(expected.map((e) => e.wireName).toList()) ||
        (category == R19Category.azaharLimitation &&
            environment != ConformanceEnvironment.azahar) ||
        (shouldSkip != (actual == ActualOutcome.skipped)) ||
        (!shouldSkip && disposition != TestDisposition.runnable)) {
      problems.add('Unclassified or unexpected outcome for ${test.id}');
      continue;
    }
    if (shouldSkip) {
      skipped++;
      if (row.containsKey('batch')) {
        problems.add('Skipped case has a batch: ${test.id}');
      }
      continue;
    }
    if (actual == ActualOutcome.pass) {
      passed++;
    } else {
      failures++;
    }
    if (row['batch']
        case {
          'run_id': final String id,
          'artifact_sha256': final String digest,
          'sdk_manifest_sha256': final String sdk,
          'count': final int count,
        }
        when isRunId(id) &&
            isDigest(digest) &&
            isDigest(sdk) &&
            sdkManifestDigests.contains(sdk) &&
            count > 0) {
      final receipt = (
        digest: digest,
        sdk: sdk,
        count: count,
        options: batchProfile(profile),
      );
      if (!batches.containsKey(id)) {
        if (seenRunIds != null && !seenRunIds.add(id)) {
          problems.add('Reused run_id $id across reports');
        }
        batches[id] = receipt;
      } else if (batches[id] != receipt) {
        problems.add('Inconsistent batch for ${test.id}');
      }
      if (profile.requiresOwnApp && count != 1) {
        problems.add('Inconsistent batch for ${test.id}');
      }
      sizes[id] = (sizes[id] ?? 0) + 1;
    } else {
      problems.add('No completed device batch for ${test.id}');
    }
  }
  for (final MapEntry(:key, :value) in batches.entries) {
    if (sizes[key] != value.count) problems.add('Incomplete device batch $key');
  }
  final executed = passed + failures;
  final summary = report['summary'];
  if (executed == 0 ||
      summary is! JsonObject ||
      summary['discovered'] != entries.length ||
      summary['runnable'] != executed ||
      summary['executed'] != executed ||
      (summary['pending'] ?? 0) != 0 ||
      summary['passed'] != passed ||
      summary['expected_failures'] != failures ||
      summary['unexpected_failures'] != 0 ||
      summary['skipped'] != skipped ||
      summary['stale_rules'] != 0) {
    problems.add('Runtime summary does not match the individual outcomes');
  }
  return problems;
}

bool isDigest(Object? value) =>
    value is String && _digestPattern.hasMatch(value);

bool isRunId(Object? value) => value is String && _runIdPattern.hasMatch(value);

/// A device checks the program's behavior. The upstream VM's graph matchers
/// additionally check the ARM backend actually performed each transformation.
List<String> ilProblems({
  required Iterable<UpstreamCase> cases,
  required JsonObject report,
  required String kernelSha256,
  required String snapshotSha256,
  required String platformSha256,
}) {
  final rows = (report['results']! as List<Object?>).cast<JsonObject>();
  final expected = cases.where((test) => test.requiresIl).map((t) => t.id);
  return [
    if (report['schema'] != 1 ||
        report['mode'] != 'aot' ||
        report['inventorySha256'] != pinnedSuiteDigests[ConformanceMode.aot] ||
        !isDigest(kernelSha256) ||
        report['kernelSha256'] != kernelSha256 ||
        !isDigest(snapshotSha256) ||
        report['snapshotSha256'] != snapshotSha256 ||
        !isDigest(platformSha256) ||
        report['platformSha256'] != platformSha256)
      'Wrong IL compiler, snapshot generator, platform or inventory',
    ...reconcileIds(expected, rows.map((r) => r['id']! as String)),
    for (final row in rows)
      if (row['outcome'] != 'pass' ||
          !isDigest(row['graphSha256']) ||
          row['matches'] is! int ||
          (row['matches']! as int) <= 0)
        'Unverified optimized ARM graph for ${row['id']}',
  ];
}

List<JsonObject> _requireResultRows(JsonObject report, String label) {
  final raw = report['results'];
  if (raw is! List<Object?> || !raw.every((row) => row is JsonObject)) {
    throw FormatException('Invalid $label results list');
  }
  return raw.cast<JsonObject>();
}

/// Summarizes a full IL check report for inline release records.
JsonObject summarizeIlReport(
  JsonObject report, {
  required String reportSha256,
}) {
  final rows = _requireResultRows(report, 'IL');
  final passed = rows.where((row) => row['outcome'] == 'pass').length;
  return {
    'mode': report['mode'],
    'inventory_sha256': report['inventorySha256'],
    'kernel_sha256': report['kernelSha256'],
    'snapshot_sha256': report['snapshotSha256'],
    'platform_sha256': report['platformSha256'],
    'report_sha256': reportSha256,
    'passed': passed,
    'total': rows.length,
  };
}

/// Summarizes a full compile-negative report for inline release records.
JsonObject summarizeNegativeReport(
  JsonObject report, {
  required String reportSha256,
}) {
  final rows = _requireResultRows(report, 'negative');
  var matched = 0;
  var excluded = 0;
  var mismatches = 0;
  for (final row in rows) {
    switch (row['outcome']) {
      case 'compile-error':
        matched++;
      case 'upstream-excluded':
        excluded++;
      default:
        mismatches++;
    }
  }
  return {
    'mode': report['mode'],
    'inventory_sha256': report['inventorySha256'],
    'kernel_sha256': report['kernelSha256'],
    'platform_sha256': report['platformSha256'],
    'report_sha256': reportSha256,
    'matched': matched,
    'excluded': excluded,
    'mismatches': mismatches,
    'total': rows.length,
  };
}

/// A refusal, infrastructure error, or unrelated compiler crash cannot
/// satisfy a compile-negative expectation.
List<String> negativeProblems({
  required Iterable<UpstreamCase> cases,
  required ConformanceMode mode,
  required JsonObject report,
  required String kernelSha256,
  required String platformSha256,
}) => negativeReportProblems(
  cases: cases,
  mode: mode,
  report: report,
  kernelSha256: kernelSha256,
  platformSha256: platformSha256,
  allowMismatches: false,
);

/// Validates every row of a compile-negative report against the pinned corpus.
/// When [allowMismatches] is true, diagnostic `'mismatch'` rows are permitted
/// while `'compile-error'` and `'upstream-excluded'` rows are still strictly
/// verified so callers cannot forge matched or excluded counts.
List<String> negativeReportProblems({
  required Iterable<UpstreamCase> cases,
  required ConformanceMode mode,
  required JsonObject report,
  required String kernelSha256,
  required String platformSha256,
  required bool allowMismatches,
}) {
  final raw = report['results'];
  if (raw is! List<Object?> ||
      !raw.every((row) => row is JsonObject && row['id'] is String)) {
    return ['Invalid negative report results list'];
  }
  final rows = raw.cast<JsonObject>();
  final expected = {
    for (final test in cases)
      if (test.kind == 'compileError') test.id: test.upstreamExclusion,
  };
  return [
    if (report['schema'] != 1 ||
        report['mode'] != mode.name ||
        report['inventorySha256'] != pinnedSuiteDigests[mode] ||
        !isDigest(kernelSha256) ||
        report['kernelSha256'] != kernelSha256 ||
        !isDigest(platformSha256) ||
        report['platformSha256'] != platformSha256)
      'Wrong compiler, platform or negative inventory',
    ...reconcileIds(expected.keys, rows.map((r) => r['id']! as String)),
    for (final row in rows)
      if (row['outcome'] == 'compile-error') ...[
        if (expected[row['id']] != null || row['exitCode'] != 254)
          'Unresolved compiler outcome for ${row['id']}',
      ] else if (row['outcome'] == 'upstream-excluded') ...[
        if (expected[row['id']] == null || row['reason'] != expected[row['id']])
          'Unresolved compiler outcome for ${row['id']}',
      ] else if (!allowMismatches || row['outcome'] != 'mismatch') ...[
        'Unresolved compiler outcome for ${row['id']}',
      ],
  ];
}

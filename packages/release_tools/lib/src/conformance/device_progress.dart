import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'batch_harness.dart';
import 'bounded_file.dart';
import 'models.dart';
import 'platform_fixtures.dart';
import 'qualification.dart';
import 'upstream_inventory.dart';

/// Rebuild the same harness with a fixed token to compare its inputs across
/// runs. A change in order, timeout, harness or compiler options invalidates it.
String batchFingerprint(
  List<TestCase> tests,
  Duration timeout,
  ConformanceMode mode,
) {
  final profile = tests.first;
  final harness = generateBatchEntrypoint(
    tests,
    batchToken: 'progress',
    mode: mode,
    ctrFixtures: true,
    perTestTimeout: timeout,
  );
  return sha256
      .convert(
        utf8.encode(
          jsonEncode([
            mode.configurationDefine,
            profile.enableAsserts,
            profile.expectsExitZero,
            profile.vmOptions,
            profile.sharedOptions,
            if (usesCo19Gc(profile)) co19GcFingerprint,
            if (tests.any(usesDylibHelper)) dylibHelperFingerprint,
            harness,
          ]),
        ),
      )
      .toString();
}

final class BatchResult {
  const BatchResult({
    required this.actual,
    this.durationMs,
    this.error,
    this.receipt,
  });

  final ActualOutcome actual;
  final int? durationMs;
  final String? error;
  final BatchReceipt? receipt;
}

/// Re-execution only reuses whole, successful batches. A reporting pass also
/// preserves completed failures so that changing the shard count cannot hide
/// a real failure as pending. The caller reevaluates today's status rules.
Future<Map<String, Map<String, BatchResult>>> readDeviceProgress({
  required File file,
  required String inventoryDigest,
  required String sdkManifestDigest,
  required ConformanceMode mode,
  required ConformanceEnvironment environment,
  bool reportOnly = false,
}) async {
  final text = await readBoundedTextFile(file, maxBytes: 64 * 1024 * 1024);
  final batches = <String, Map<String, BatchResult>>{};
  final ids = <String>{};
  final runIds = <String>{};
  for (final line in const LineSplitter().convert(text)) {
    if (line.trim().isEmpty) continue;
    final record = jsonDecode(line);
    if (record
        case {
          'inventorySha256': final String inventory,
          'mode': final String compilation,
          'environment': final String device,
          'fingerprint': final String key,
          'outcomes': final List<Object?> rows,
        }
        when inventory == inventoryDigest &&
            compilation == mode.name &&
            device == environment.name &&
            isDigest(key) &&
            rows.isNotEmpty) {
      final results = <String, BatchResult>{};
      BatchReceipt? receipt;
      if (record['sdkManifestSha256'] != null &&
          record['sdkManifestSha256'] != sdkManifestDigest) {
        continue;
      }
      for (final row in rows) {
        // Unreceipted `fail` outcomes from an aborted batch remain pending so
        // --report-only never credits partial batch failures without a receipt.
        if (reportOnly &&
            rows.length == 1 &&
            record['sdkManifestSha256'] == sdkManifestDigest &&
            row is JsonObject &&
            !row.containsKey('batch') &&
            row['matched'] == false &&
            row['disposition'] == 'runnable' &&
            row['id'] is String &&
            const {
              'compile-error',
              'crash',
              'timeout',
            }.contains(row['actual'])) {
          final error = row['error'];
          if (error != null && error is! String) {
            throw const FormatException('Invalid device progress error field');
          }
          results[row['id']! as String] = BatchResult(
            actual: ActualOutcome.tryParse(row['actual']! as String)!,
            error: error as String?,
          );
          continue;
        }
        if (row
            case {
              'id': final String id,
              'actual': final String outcome,
              'matched': final bool matched,
              'disposition': 'runnable',
              'batch': {
                'run_id': final String runId,
                'artifact_sha256': final String artifact,
                'sdk_manifest_sha256': final String sdk,
                'count': final int count,
              },
            }
            when (reportOnly || (matched && outcome == 'pass')) &&
                const {'pass', 'fail', 'timeout'}.contains(outcome) &&
                sdk == sdkManifestDigest &&
                isDigest(sdk) &&
                isRunId(runId) &&
                isDigest(artifact) &&
                count == rows.length) {
          final batch = (
            runId: runId,
            artifactSha256: artifact,
            sdkManifestSha256: sdk,
            count: count,
          );
          if (receipt != null && receipt != batch) break;
          receipt = batch;
          if (results.containsKey(id)) {
            throw FormatException('Duplicate device result for $id');
          }
          final map = row as JsonObject;
          final durationMs = map['duration_ms'];
          final error = map['error'];
          if (durationMs != null && durationMs is! int) {
            throw const FormatException(
              'Invalid device progress duration_ms field',
            );
          }
          if (error != null && error is! String) {
            throw const FormatException('Invalid device progress error field');
          }
          results[id] = BatchResult(
            actual: ActualOutcome.tryParse(outcome)!,
            durationMs: durationMs as int?,
            error: error as String?,
            receipt: batch,
          );
        } else {
          break;
        }
      }
      if (results.length != rows.length) continue;
      if (batches.containsKey(key) ||
          (receipt != null && !runIds.add(receipt.runId)) ||
          !results.keys.every(ids.add)) {
        throw const FormatException('Duplicate device progress');
      }
      batches[key] = results;
    } else {
      throw const FormatException('Incompatible device progress record');
    }
  }
  return batches;
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'batch_executor.dart';
import 'batch_harness.dart';
import 'bounded_file.dart';
import 'device_progress.dart';
import 'models.dart';
import 'platform_fixtures.dart';
import 'status_file.dart';
import 'test_discovery.dart';
import 'upstream_inventory.dart';

export 'batch_executor.dart'
    show
        BatchCompleted,
        BatchCompileFailed,
        BatchCrashed,
        BatchExecutionOutcome,
        BatchExecutor,
        BatchTimedOut,
        ConformanceInfrastructureException,
        ConformanceRunConfig,
        SubprocessBatchExecutor,
        buildDartbrewBatchArgs,
        classifyDartbrewResult,
        isValidIpv4,
        maxBatchSize,
        maxBatchTimeoutSeconds,
        maxPerTestTimeoutSeconds,
        PosixProcessInfo,
        selectSurvivingPosixDescendants,
        validateRunConfig,
        writeBatchWorkspace;

// A Windows child process can still hold its working directory while its
// last handles close. Retry only transient deletion failures, and propagate
// a persistent error rather than leaving the generated workspace behind.
Future<void> _removeWorkspace(Directory workspace) async {
  for (var attempt = 0; await workspace.exists(); attempt++) {
    try {
      await workspace.delete(recursive: true);
      return;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows ||
          !const {5, 32, 145}.contains(error.osError?.errorCode) ||
          attempt >= 6) {
        rethrow;
      }
      await Future<void>.delayed(Duration(milliseconds: 40 << attempt));
    }
  }
}

/// Orchestrates upstream Dart SDK conformance discovery, sharding, batching,
/// compile bisection, O(1) crash continuation, and status reconciliation.
final class ConformanceRunner {
  ConformanceRunner({BatchExecutor? executor})
    : _executor = executor ?? const SubprocessBatchExecutor();

  final BatchExecutor _executor;
  final Random _random = Random.secure();

  String _generateBatchToken() {
    final buffer = StringBuffer();
    for (var i = 0; i < 16; i++) {
      buffer.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  /// Runs conformance tests according to [config] and returns a complete,
  /// deterministic [ConformanceReport].
  Future<ConformanceReport> run(ConformanceRunConfig config) async {
    validateRunConfig(config);

    final normalizedSuites = [
      for (final suite in config.suites) normalizeSuiteName(suite),
    ];

    final statusFile = config.statusFilePath != null
        ? StatusFile.parse(
            await readBoundedTextFile(File(config.statusFilePath!)),
          )
        : const StatusFile(<StatusRule>[]);

    final inventoryPath = config.inventoryPath;
    final inventory = inventoryPath == null
        ? null
        : await UpstreamInventory.read(File(inventoryPath), config.mode);
    final sdk = Directory(await config.dartSdk.resolveSymbolicLinks());
    final allDiscovered =
        inventory?.runtimeCases(sdk, normalizedSuites) ??
        await discoverConformanceTests(dartSdk: sdk, suites: normalizedSuites);

    final shardTests = _selectShard(
      allDiscovered,
      shardIndex: config.shardIndex,
      shardCount: config.shardCount,
    );

    final staleRules = statusFile.findStaleRules(
      discoveredTestIds: [
        for (final test in allDiscovered) ...[
          test.id,
          ...?inventory?.cases[test.id]?.fixtureSelectors,
        ],
      ],
      mode: config.mode,
      environment: config.environment,
      suites:
          inventory != null &&
              normalizedSuites.toSet().containsAll(requiredSuites)
          ? const []
          : normalizedSuites,
    );

    final matchedRules = <String, StatusRule?>{};
    final runnable = <TestCase>[];
    final outcomesById = <String, TestOutcome>{};

    for (final test in shardTests) {
      final rule = statusFile.match(
        test.id,
        mode: config.mode,
        environment: config.environment,
        fixtures: inventory?.cases[test.id]?.fixtureSelectors ?? const [],
      );
      matchedRules[test.id] = rule;

      if (rule != null && rule.expectsSkip) {
        outcomesById[test.id] = TestOutcome(
          id: test.id,
          suite: test.suite,
          disposition: TestDisposition.statusSkipped,
          actual: ActualOutcome.skipped,
          expected: rule.expectedOutcomes,
          matched: true,
          r19Category: rule.r19Category,
          rulePattern: rule.pattern,
          reason: rule.comment ?? 'Skipped by status file',
        );
        continue;
      }

      if (test.disposition != TestDisposition.runnable) {
        final expected = rule?.expectedOutcomes ?? const [ExpectedOutcome.skip];
        final matched =
            (inventory == null ||
                test.disposition == TestDisposition.upstreamExcluded) &&
            expected.any(
              (expectation) => ActualOutcome.skipped.matches(expectation),
            );
        outcomesById[test.id] = TestOutcome(
          id: test.id,
          suite: test.suite,
          disposition: test.disposition,
          actual: ActualOutcome.skipped,
          expected: expected,
          matched: matched,
          r19Category:
              rule?.r19Category ?? (matched ? R19Category.outOfScope : null),
          rulePattern: rule?.pattern,
          reason: test.dispositionReason,
        );
        continue;
      }

      inventory?.cases[test.id]!.verifiedSource(sdk);
      runnable.add(test);
    }

    if (runnable.isNotEmpty) {
      final resume = config.resumeFrom;
      final sdkPath = config.ctrSdkPath;
      final manifestDigest =
          sdkPath != null && (config.progressFile != null || resume != null)
          ? sha256
                .convert(
                  await readBoundedBytes(File(p.join(sdkPath, 'sdk.json'))),
                )
                .toString()
          : null;
      final completed = resume == null
          ? const <String, Map<String, BatchResult>>{}
          : await readDeviceProgress(
              file: resume,
              inventoryDigest: inventory!.digest,
              sdkManifestDigest: manifestDigest!,
              mode: config.mode,
              environment: config.environment,
              reportOnly: config.reportOnly,
            );
      final workspace = config.reportOnly
          ? null
          : await Directory.systemTemp.createTemp('dartbrew-conformance-');
      try {
        Directory? gcWorkspace;
        if (workspace != null) {
          await writeBatchWorkspace(dartSdk: sdk, workspace: workspace);
          final gc = runnable.where(usesCo19Gc);
          final deviceFixtures =
              config.environment != ConformanceEnvironment.host &&
              inventory != null;
          if (deviceFixtures && runnable.any(usesDylibHelper)) {
            await stageDylibOpen(sdk, workspace);
          }
          if (deviceFixtures && gc.isNotEmpty) {
            gcWorkspace = await workspace.createTemp('co19-gc-');
            await writeBatchWorkspace(dartSdk: sdk, workspace: gcWorkspace);
            await stageCo19Gc(sdk, gcWorkspace, gc);
            await File(p.join(gcWorkspace.path, 'pubspec.yaml')).writeAsString(
              'dartbrew:\n  native:\n    sources:\n      - trigger_gc.c\n',
              mode: FileMode.append,
            );
          }
        }
        var batchSerial = 0;
        for (final chunk in resumeBatches(runnable, completed, config)) {
          final fingerprint = config.progressFile != null || resume != null
              ? batchFingerprint(chunk, config.perTestTimeout, config.mode)
              : null;
          final previous = completed[fingerprint];
          if (previous != null &&
              (previous.length != chunk.length ||
                  !chunk.every((t) => previous.containsKey(t.id)))) {
            throw const FormatException(
              'Device progress has different test IDs',
            );
          }
          final rawResults =
              previous ??
              (workspace == null
                  ? {
                      for (final test in chunk)
                        test.id: const BatchResult(
                          actual: ActualOutcome.pending,
                        ),
                    }
                  : await _executeSlice(
                      chunk,
                      workspace: gcWorkspace != null && usesCo19Gc(chunk.first)
                          ? gcWorkspace
                          : workspace,
                      config: config,
                      nextBatchId: () => ++batchSerial,
                    ));
          for (final test in chunk) {
            final result = rawResults[test.id];
            if (result == null) {
              throw StateError(
                'Conformance runner lost accounting for test ${test.id}',
              );
            }
            final rule = matchedRules[test.id];
            final expected =
                rule?.expectedOutcomes ??
                (test.expectsRuntimeError
                    ? const [ExpectedOutcome.runtimeError]
                    : const [ExpectedOutcome.pass]);
            final matched =
                (!config.reportOnly ||
                    config.inventoryPath == null ||
                    result.receipt != null) &&
                expected.any(
                  (expectation) => result.actual.matches(expectation),
                );
            outcomesById[test.id] = TestOutcome(
              id: test.id,
              suite: test.suite,
              disposition: test.disposition,
              actual: result.actual,
              expected: expected,
              matched: matched,
              r19Category: rule?.r19Category,
              rulePattern: rule?.pattern,
              reason: rule?.comment ?? test.dispositionReason,
              durationMs: result.durationMs,
              receipt: result.receipt,
              error: result.error,
            );
          }
          final progress = config.progressFile;
          if (progress != null) {
            // A failed compile can bisect the requested chunk. Preserve the
            // actual linked applications, each with its own receipt.
            final groups = <String, List<TestCase>>{};
            for (final test in chunk) {
              final run = rawResults[test.id]!.receipt?.runId;
              // A failed compile or a crash never produces an app receipt.
              // Preserve the diagnostic separately without crediting any
              // incomplete application as a successful run.
              (groups[run ?? 'incomplete:${test.id}'] ??= []).add(test);
            }
            final records = StringBuffer();
            for (final batch in groups.values) {
              records.writeln(
                jsonEncode({
                  'inventorySha256': inventory?.digest,
                  'sdkManifestSha256': ?manifestDigest,
                  'fingerprint': groups.length == 1
                      ? fingerprint
                      : batchFingerprint(
                          batch,
                          config.perTestTimeout,
                          config.mode,
                        ),
                  'environment': config.environment.name,
                  'mode': config.mode.name,
                  'outcomes': [
                    for (final test in batch) outcomesById[test.id]!.toJson(),
                  ],
                }),
              );
            }
            await progress.writeAsString(
              records.toString(),
              mode: FileMode.append,
              flush: true,
            );
          }
        }
      } finally {
        if (workspace != null) await _removeWorkspace(workspace);
      }
    }

    return _assembleReport(
      config: config,
      inventorySha256: inventory?.digest,
      normalizedSuites: normalizedSuites,
      shardTests: shardTests,
      runnableCount: runnable.length,
      outcomesById: outcomesById,
      staleRules: staleRules,
    );
  }

  List<TestCase> _selectShard(
    List<TestCase> allDiscovered, {
    required int shardIndex,
    required int shardCount,
  }) {
    final shardTests = <TestCase>[];
    for (var i = 0; i < allDiscovered.length; i++) {
      if ((i % shardCount) + 1 == shardIndex) {
        shardTests.add(allDiscovered[i]);
      }
    }
    return shardTests;
  }

  ConformanceReport _assembleReport({
    required ConformanceRunConfig config,
    required String? inventorySha256,
    required List<String> normalizedSuites,
    required List<TestCase> shardTests,
    required int runnableCount,
    required Map<String, TestOutcome> outcomesById,
    required List<StatusRule> staleRules,
  }) {
    final outcomes = <TestOutcome>[
      for (final test in shardTests) outcomesById[test.id]!,
    ];
    if (outcomes.length != shardTests.length) {
      throw StateError(
        'Outcome count (${outcomes.length}) != discovered count (${shardTests.length}).',
      );
    }

    var executedCount = 0;
    var passedCount = 0;
    var expectedFailureCount = 0;
    var unexpectedFailureCount = 0;
    var skippedCount = 0;

    for (final outcome in outcomes) {
      if (outcome.actual == ActualOutcome.pending) continue;
      if (outcome.actual == ActualOutcome.skipped) {
        skippedCount++;
        if (!outcome.matched) {
          unexpectedFailureCount++;
        }
        continue;
      }
      executedCount++;
      if (outcome.actual == ActualOutcome.pass && outcome.matched) {
        passedCount++;
      } else if (outcome.matched) {
        expectedFailureCount++;
      } else {
        unexpectedFailureCount++;
      }
    }

    return ConformanceReport(
      mode: config.mode,
      inventorySha256: inventorySha256,
      environment: config.environment,
      shardIndex: config.shardIndex,
      shardCount: config.shardCount,
      suites: List<String>.unmodifiable(normalizedSuites),
      discoveredCount: shardTests.length,
      runnableCount: runnableCount,
      executedCount: executedCount,
      passedCount: passedCount,
      expectedFailureCount: expectedFailureCount,
      unexpectedFailureCount: unexpectedFailureCount,
      skippedCount: skippedCount,
      staleRules: staleRules,
      outcomes: List<TestOutcome>.unmodifiable(outcomes),
    );
  }

  Future<Map<String, BatchResult>> _executeSlice(
    List<TestCase> slice, {
    required Directory workspace,
    required ConformanceRunConfig config,
    required int Function() nextBatchId,
  }) async {
    final results = <String, BatchResult>{};
    if (slice.isEmpty) return results;

    final batchNumber = nextBatchId();
    final batchToken = _generateBatchToken();
    final entrypoint = File(p.join(workspace.path, 'batch_$batchNumber.dart'));
    await entrypoint.writeAsString(
      generateBatchEntrypoint(
        slice,
        batchToken: batchToken,
        mode: config.mode,
        ctrFixtures:
            config.environment != ConformanceEnvironment.host &&
            config.inventoryPath != null,
        perTestTimeout: config.perTestTimeout,
      ),
    );

    final execution = await _executor.executeBatch(
      tests: slice,
      workspace: workspace,
      entrypoint: entrypoint,
      batchToken: batchToken,
      config: config,
    );

    if (execution is BatchCompileFailed) {
      return _bisectSlice(
        slice,
        singleOutcome: ActualOutcome.compileError,
        fallbackError: execution.diagnostic.isEmpty
            ? 'Batch compile failed'
            : execution.diagnostic,
        workspace: workspace,
        config: config,
        nextBatchId: nextBatchId,
      );
    }

    if (execution is BatchProcessExit) {
      final test = slice.single;
      if (!test.expectsExitZero || !test.requiresOwnApp) {
        throw const ConformanceInfrastructureException(
          'Unexpected process exit receipt',
        );
      }
      return {
        test.id: BatchResult(
          actual: ActualOutcome.pass,
          receipt: execution.receipt,
        ),
      };
    }

    // Strict sequential state machine: each index must emit `start` before
    // `end`, must match its expected test ID, and may emit `end` at most once.
    final endedIndices = <int>{};
    int? activeIndex;
    var expectedNextIndex = 0;
    for (final event in execution.events) {
      switch (event) {
        case BatchTestStart(:final index, :final id):
          if (activeIndex == null &&
              index == expectedNextIndex &&
              index < slice.length &&
              slice[index].id == id) {
            activeIndex = index;
          }
        case BatchTestEnd(
          :final index,
          :final id,
          :final outcome,
          :final durationMs,
          :final error,
        ):
          if (activeIndex == index &&
              index < slice.length &&
              slice[index].id == id &&
              !endedIndices.contains(index)) {
            endedIndices.add(index);
            results[id] = BatchResult(
              actual: outcome,
              receipt: execution is BatchCompleted ? execution.receipt : null,
              durationMs: durationMs,
              error: error,
            );
            activeIndex = null;
            expectedNextIndex = index + 1;
          }
        case BatchDoneEvent():
          break;
      }
    }

    if (endedIndices.length == slice.length) {
      final events = execution.events;
      if (execution is! BatchCompleted ||
          events.length != slice.length * 2 + 1 ||
          events.last is! BatchDoneEvent ||
          (events.last as BatchDoneEvent).count != slice.length) {
        throw ConformanceInfrastructureException(
          'Batch $batchNumber reported all test outcomes but did not finish '
          'cleanly. ${execution.diagnostic}',
        );
      }
      return results;
    }

    // Outer batch timeout: retry unfinished tail (including activeIndex) when
    // earlier tests already made progress; only blame `timeout` when no
    // progress occurred on activeIndex or the slice is down to 1 test.
    if (execution is BatchTimedOut) {
      if (slice.length == 1) {
        results[slice.single.id] = BatchResult(
          actual: ActualOutcome.timeout,
          error: execution.diagnostic.isEmpty
              ? 'Batch timed out running ${slice.single.id}'
              : execution.diagnostic,
        );
        return results;
      }
      if (endedIndices.isNotEmpty) {
        return _continueRemaining(
          slice,
          results: results,
          workspace: workspace,
          config: config,
          nextBatchId: nextBatchId,
        );
      }
      if (activeIndex != null) {
        final culprit = slice[activeIndex];
        results[culprit.id] = BatchResult(
          actual: ActualOutcome.timeout,
          error: execution.diagnostic.isEmpty
              ? 'Batch timed out during ${culprit.id}'
              : execution.diagnostic,
        );
        return _continueRemaining(
          slice,
          results: results,
          workspace: workspace,
          config: config,
          nextBatchId: nextBatchId,
        );
      }
      return _bisectSlice(
        slice,
        singleOutcome: ActualOutcome.timeout,
        fallbackError: execution.diagnostic.isEmpty
            ? 'Batch timed out before emitting start event'
            : execution.diagnostic,
        workspace: workspace,
        config: config,
        nextBatchId: nextBatchId,
      );
    }

    // Crash after `start` for activeIndex: pinpoint culprit in O(1) and
    // continue directly with the remaining tail without binary bisection.
    if (activeIndex != null) {
      final culprit = slice[activeIndex];
      results[culprit.id] = BatchResult(
        actual: ActualOutcome.crash,
        error: execution.diagnostic.isEmpty
            ? 'Batch terminated during ${culprit.id}'
            : execution.diagnostic,
      );
      return _continueRemaining(
        slice,
        results: results,
        workspace: workspace,
        config: config,
        nextBatchId: nextBatchId,
      );
    }

    if (endedIndices.isNotEmpty) {
      return _continueRemaining(
        slice,
        results: results,
        workspace: workspace,
        config: config,
        nextBatchId: nextBatchId,
      );
    }

    // Pre-start crash (e.g., snapshot/static-initializer crash before test 0
    // emitted `start`): bisect in O(log N) to isolate culprit.
    return _bisectSlice(
      slice,
      singleOutcome: ActualOutcome.crash,
      fallbackError: execution.diagnostic.isEmpty
          ? 'Batch crashed before emitting start event'
          : execution.diagnostic,
      workspace: workspace,
      config: config,
      nextBatchId: nextBatchId,
    );
  }

  Future<Map<String, BatchResult>> _continueRemaining(
    List<TestCase> slice, {
    required Map<String, BatchResult> results,
    required Directory workspace,
    required ConformanceRunConfig config,
    required int Function() nextBatchId,
  }) async {
    final remaining = <TestCase>[
      for (final test in slice)
        if (!results.containsKey(test.id)) test,
    ];
    if (remaining.isNotEmpty) {
      results.addAll(
        await _executeSlice(
          remaining,
          workspace: workspace,
          config: config,
          nextBatchId: nextBatchId,
        ),
      );
    }
    return results;
  }

  Future<Map<String, BatchResult>> _bisectSlice(
    List<TestCase> slice, {
    required ActualOutcome singleOutcome,
    required String fallbackError,
    required Directory workspace,
    required ConformanceRunConfig config,
    required int Function() nextBatchId,
  }) async {
    if (slice.length == 1) {
      return <String, BatchResult>{
        slice.single.id: BatchResult(
          actual: singleOutcome,
          error: fallbackError,
        ),
      };
    }
    final midpoint = slice.length ~/ 2;
    var first = slice.sublist(0, midpoint);
    var second = slice.sublist(midpoint);
    // A front-end diagnostic frequently identifies a particular library.
    // Recompile both groups so a path in an error can never determine a
    // verdict. This avoids uploading every half of a large failing batch.
    if (singleOutcome == ActualOutcome.compileError) {
      final diagnostic = fallbackError.replaceAll('\\', '/');
      final mentioned = slice
          .where(
            (test) => diagnostic.contains(
              '${test.relativePath.replaceAll('\\', '/')}:',
            ),
          )
          .toSet();
      if (mentioned.isNotEmpty && mentioned.length <= midpoint) {
        first = mentioned.toList();
        second = slice.where((test) => !mentioned.contains(test)).toList();
      }
    }
    final left = await _executeSlice(
      first,
      workspace: workspace,
      config: config,
      nextBatchId: nextBatchId,
    );
    final right = await _executeSlice(
      second,
      workspace: workspace,
      config: config,
      nextBatchId: nextBatchId,
    );
    return <String, BatchResult>{...left, ...right};
  }
}

/// Rebuild each recorded harness in its original order. This permits an
/// aggregate report over independent shards without splitting a receipt or
/// reusing a batch after any fixture, timeout, or compile option changed.
Iterable<List<TestCase>> resumeBatches(
  List<TestCase> tests,
  Map<String, Map<String, BatchResult>> completed,
  ConformanceRunConfig config,
) sync* {
  if (completed.isEmpty) {
    yield* conformanceBatches(tests, config.batchSize);
    return;
  }
  final remaining = {for (final test in tests) test.id: test};
  for (final entry in completed.entries) {
    final ids = entry.value.keys;
    if (!ids.every(remaining.containsKey)) continue;
    final batch = [for (final id in ids) remaining[id]!];
    // A variant may now require a different flag or a standalone app even
    // when the first test (and therefore the old compile profile) is unchanged.
    if (conformanceBatches(batch, batch.length).length != 1 ||
        batchFingerprint(batch, config.perTestTimeout, config.mode) !=
            entry.key) {
      continue;
    }
    for (final id in ids) {
      remaining.remove(id);
    }
    yield batch;
  }
  yield* conformanceBatches(remaining.values.toList(), config.batchSize);
}

/// A linked program has one assertion setting, declaration map and VM.
/// The compiler comparison probes each expanded multitest independently.
/// On device each variant has a distinct import and runs in its own isolate.
Iterable<List<TestCase>> conformanceBatches(
  List<TestCase> tests,
  int size, {
  bool isolateMultitests = false,
}) sync* {
  if (size < 1) throw ArgumentError.value(size, 'size');
  final groups = <String, List<TestCase>>{};
  for (final test in tests) {
    final key = test.requiresOwnApp || (isolateMultitests && test.isMultitest)
        ? 'standalone:${test.id}'
        : batchProfile(test);
    (groups[key] ??= []).add(test);
  }
  for (final group in groups.values) {
    for (var i = 0; i < group.length; i += size) {
      yield group.sublist(i, min(group.length, i + size));
    }
  }
}

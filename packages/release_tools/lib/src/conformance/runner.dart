import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'batch_executor.dart';
import 'batch_harness.dart';
import 'bounded_file.dart';
import 'models.dart';
import 'status_file.dart';
import 'test_discovery.dart';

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

    final allDiscovered = await discoverConformanceTests(
      dartSdk: config.dartSdk,
      suites: normalizedSuites,
    );

    final shardTests = _selectShard(
      allDiscovered,
      shardIndex: config.shardIndex,
      shardCount: config.shardCount,
    );

    final staleRules = statusFile.findStaleRules(
      discoveredTestIds: [for (final test in allDiscovered) test.id],
      mode: config.mode,
      environment: config.environment,
      suites: normalizedSuites,
    );

    final matchedRules = <String, StatusRule?>{};
    final runnable = <TestCase>[];
    final outcomesById = <String, TestOutcome>{};

    for (final test in shardTests) {
      final rule = statusFile.match(
        test.id,
        mode: config.mode,
        environment: config.environment,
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
        final matched = expected.any(
          (expectation) => ActualOutcome.skipped.matches(expectation),
        );
        outcomesById[test.id] = TestOutcome(
          id: test.id,
          suite: test.suite,
          disposition: test.disposition,
          actual: ActualOutcome.skipped,
          expected: expected,
          matched: matched,
          r19Category: rule?.r19Category ?? R19Category.outOfScope,
          rulePattern: rule?.pattern,
          reason: test.dispositionReason,
        );
        continue;
      }

      runnable.add(test);
    }

    if (runnable.isNotEmpty) {
      final workspace = await Directory.systemTemp.createTemp(
        'dartbrew-conformance-',
      );
      try {
        await writeBatchWorkspace(
          dartSdk: config.dartSdk,
          workspace: workspace,
        );
        var batchSerial = 0;
        for (
          var offset = 0;
          offset < runnable.length;
          offset += config.batchSize
        ) {
          final end = (offset + config.batchSize < runnable.length)
              ? offset + config.batchSize
              : runnable.length;
          final chunk = runnable.sublist(offset, end);
          final rawResults = await _executeSlice(
            chunk,
            workspace: workspace,
            config: config,
            nextBatchId: () => ++batchSerial,
          );
          for (final test in chunk) {
            final result = rawResults[test.id];
            if (result == null) {
              throw StateError(
                'Conformance runner lost accounting for test ${test.id}',
              );
            }
            final rule = matchedRules[test.id];
            final expected =
                rule?.expectedOutcomes ?? const [ExpectedOutcome.pass];
            final matched = expected.any(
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
              reason: rule?.comment,
              durationMs: result.durationMs,
              error: result.error,
            );
          }
        }
      } finally {
        if (await workspace.exists()) {
          await workspace.delete(recursive: true);
        }
      }
    }

    return _assembleReport(
      config: config,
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

  Future<Map<String, _RawTestResult>> _executeSlice(
    List<TestCase> slice, {
    required Directory workspace,
    required ConformanceRunConfig config,
    required int Function() nextBatchId,
  }) async {
    final results = <String, _RawTestResult>{};
    if (slice.isEmpty) return results;

    final batchNumber = nextBatchId();
    final batchToken = _generateBatchToken();
    final entrypoint = File(p.join(workspace.path, 'batch_$batchNumber.dart'));
    await entrypoint.writeAsString(
      generateBatchEntrypoint(
        slice,
        batchToken: batchToken,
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
            results[id] = _RawTestResult(
              actual: outcome,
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
      return results;
    }

    // Outer batch timeout: retry unfinished tail (including activeIndex) when
    // earlier tests already made progress; only blame `timeout` when no
    // progress occurred on activeIndex or the slice is down to 1 test.
    if (execution is BatchTimedOut) {
      if (slice.length == 1) {
        results[slice.single.id] = _RawTestResult(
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
        results[culprit.id] = _RawTestResult(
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
      results[culprit.id] = _RawTestResult(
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

  Future<Map<String, _RawTestResult>> _continueRemaining(
    List<TestCase> slice, {
    required Map<String, _RawTestResult> results,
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

  Future<Map<String, _RawTestResult>> _bisectSlice(
    List<TestCase> slice, {
    required ActualOutcome singleOutcome,
    required String fallbackError,
    required Directory workspace,
    required ConformanceRunConfig config,
    required int Function() nextBatchId,
  }) async {
    if (slice.length == 1) {
      return <String, _RawTestResult>{
        slice.single.id: _RawTestResult(
          actual: singleOutcome,
          error: fallbackError,
        ),
      };
    }
    final midpoint = slice.length ~/ 2;
    final left = await _executeSlice(
      slice.sublist(0, midpoint),
      workspace: workspace,
      config: config,
      nextBatchId: nextBatchId,
    );
    final right = await _executeSlice(
      slice.sublist(midpoint),
      workspace: workspace,
      config: config,
      nextBatchId: nextBatchId,
    );
    return <String, _RawTestResult>{...left, ...right};
  }
}

final class _RawTestResult {
  const _RawTestResult({required this.actual, this.durationMs, this.error});

  final ActualOutcome actual;
  final int? durationMs;
  final String? error;
}

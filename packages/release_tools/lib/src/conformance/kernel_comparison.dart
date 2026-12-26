import 'dart:io';

import 'package:path/path.dart' as p;

import 'batch_harness.dart';
import 'compiler_tool.dart';
import 'models.dart';
import 'negative_compiler.dart';
import 'platform_fixtures.dart';
import 'runner.dart' show conformanceBatches;
import 'status_file.dart';
import 'upstream_inventory.dart';

/// Selects the console cases that actually require kernel generation.
/// Compile-negative cases have their own diagnostic oracle in check_negatives.
List<TestCase> consolePrograms(
  UpstreamInventory inventory,
  Directory sdk,
  StatusFile status,
) {
  final programs = inventory.runtimeCases(sdk, requiredSuites.toList());
  final stale = status.findStaleRules(
    discoveredTestIds: [
      for (final test in programs) ...[
        test.id,
        ...inventory.cases[test.id]!.fixtureSelectors,
      ],
    ],
    mode: inventory.mode,
    environment: ConformanceEnvironment.hardware,
  );
  if (stale.isNotEmpty) {
    throw FormatException('Stale status rule: ${stale.first.pattern}');
  }
  final selected = <TestCase>[];
  for (final test in programs) {
    final rule = status.match(
      test.id,
      mode: inventory.mode,
      environment: ConformanceEnvironment.hardware,
      fixtures: inventory.cases[test.id]!.fixtureSelectors,
    );
    if (rule?.expectsSkip == true ||
        test.disposition == TestDisposition.upstreamExcluded) {
      continue;
    }
    if (test.disposition != TestDisposition.runnable) {
      throw FormatException('Unhandled directive on ${test.id}');
    }
    inventory.cases[test.id]!.verifiedSource(sdk);
    selected.add(test);
  }
  return selected;
}

/// Keeps diagnostic rejections distinct from timeouts, missing outputs and
/// compiler failures. Matching failures never count as a successful build.
JsonObject kernelOutcome(CompilerResult result, {required bool hasKernel}) {
  final errors = compilerErrors(result.output);
  final outcome = switch (result.code) {
    _ when result.timedOut => 'timeout',
    _ when result.truncated => 'compiler-failure',
    0 when hasKernel && errors.isEmpty => 'compiled',
    254 when errors.isNotEmpty => 'rejected',
    _ => 'compiler-failure',
  };
  return {
    'outcome': outcome,
    'exitCode': result.code,
    if (outcome != 'compiled')
      'diagnostic': result.output.trim().split('\n').take(8).join('\n'),
  };
}

/// Compiles identical entry points under two front ends. A failure on either
/// side splits the batch until the offending program runs in isolation.
/// The comparison never executes kernels or produces a device receipt.
Future<List<JsonObject>> compareKernels({
  required List<TestCase> programs,
  required ConformanceMode mode,
  required Directory sdk,
  required File kernel,
  required File platform,
  required File referenceRuntime,
  required File referenceCompiler,
  required File referencePlatform,
  required void Function(int completed) onProgress,
}) async {
  final work = await Directory.systemTemp.createTemp('ctr-compare-');
  final source = File(p.join(work.path, 'batch.dart'));
  final output = File(p.join(work.path, 'batch.dill'));
  final config = File.fromUri(
    sdk.uri.resolve('.dart_tool/package_config.json'),
  );
  final rows = <JsonObject>[];
  Future<JsonObject> compile(TestCase profile, {required bool ctr}) async {
    if (await output.exists()) await output.delete();
    final result = await runCompilerTool(ctr ? kernel : referenceRuntime, sdk, [
      if (!ctr) referenceCompiler.absolute.path,
      if (mode == ConformanceMode.aot) '--aot',
      if (profile.enableAsserts) '--enable-asserts',
      mode.configurationDefine,
      ...profile.sharedOptions,
      '--platform=${(ctr ? platform : referencePlatform).absolute.path}',
      '--packages=${config.absolute.path}',
      '--output=${output.path}',
      source.path,
    ]);
    return kernelOutcome(
      result,
      hasKernel: await output.exists() && await output.length() > 0,
    );
  }

  Future<void> compare(List<TestCase> batch) async {
    await source.writeAsString(
      generateBatchEntrypoint(
        batch,
        batchToken: 'comparison',
        mode: mode,
        ctrFixtures: true,
      ),
    );
    final target = await compile(batch.first, ctr: true);
    final stock = await compile(batch.first, ctr: false);
    if (batch.length > 1 &&
        (target['outcome'] != 'compiled' || stock['outcome'] != 'compiled')) {
      final middle = batch.length ~/ 2;
      await compare(batch.sublist(0, middle));
      await compare(batch.sublist(middle));
      return;
    }
    for (final test in batch) {
      rows.add({'id': test.id, 'ctr': target, 'stock': stock});
    }
    onProgress(rows.length);
  }

  try {
    if (!await config.exists()) {
      throw FileSystemException('Missing SDK package config', config.path);
    }
    final gc = programs.where(usesCo19Gc);
    if (gc.isNotEmpty) await stageCo19Gc(sdk, work, gc);
    if (programs.any(usesDylibHelper)) await stageDylibOpen(sdk, work);
    for (final batch in conformanceBatches(
      programs,
      100,
      isolateMultitests: true,
    )) {
      await compare(batch);
    }
    final issues = reconcileIds(
      programs.map((test) => test.id),
      rows.map((row) => row['id']! as String),
    );
    if (issues.isNotEmpty) throw StateError(issues.join('\n'));
    return rows
      ..sort((a, b) => (a['id']! as String).compareTo(b['id']! as String));
  } finally {
    await work.delete(recursive: true);
  }
}

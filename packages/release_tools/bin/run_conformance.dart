import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/bounded_file.dart';
import 'package:release_tools/src/conformance/models.dart';
import 'package:release_tools/src/conformance/public_api_inventory.dart';
import 'package:release_tools/src/conformance/runner.dart';

const _usage =
    'Runs upstream Dart SDK conformance suites in batched CTR or host runs.\n\n'
    'Usage: run_conformance --dart-sdk <sdk-checkout> [options]';

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption(
      'dart-sdk',
      help:
          'Path to the upstream Dart SDK checkout containing tests/ and pkg/.',
    )
    ..addMultiOption(
      'suite',
      defaultsTo: const ['lib/math'],
      help:
          'Suite path or exact pinned runtime ID with --inventory (repeatable).',
    )
    ..addOption('status-file', help: 'Path to ctr.status expectations file.')
    ..addOption(
      'inventory',
      help: 'Pinned per-mode SDK inventory for release qualification.',
    )
    ..addFlag(
      'report-only',
      negatable: false,
      help:
          'Account for every selected ID without launching a device. '
          'Only complete matching batches from --resume-from are credited. '
          'Pending cases produce a nonzero exit.',
    )
    ..addOption(
      'progress',
      help: 'Append completed batches to this diagnostic JSONL file.',
    )
    ..addOption(
      'resume-from',
      help:
          'Reuse whole batches for this --inventory and --ctr-sdk. '
          'Disjoint shard logs can be concatenated. --report-only retains '
          'completed failures. A live run retries them.',
    )
    ..addOption(
      'public-api-inventory',
      help:
          'Optional path to public_api_inventory.json to reconcile against '
          '<dart-sdk>/sdk/lib/libraries.json before running suites.',
    )
    ..addOption(
      'mode',
      allowed: const ['aot', 'jit'],
      defaultsTo: 'aot',
      help: 'Compilation mode (aot or jit).',
    )
    ..addOption(
      'environment',
      allowed: const ['azahar', 'hardware', 'host'],
      defaultsTo: 'azahar',
      help: 'Target execution environment.',
    )
    ..addOption(
      'ctr-sdk',
      help: 'Path to extracted dartbrew CTR SDK (forwarded to dartbrew --sdk).',
    )
    ..addOption(
      'dartbrew-bin',
      help:
          'Path to compiled dartbrew executable (if omitted, uses --dartbrew-script).',
    )
    ..addOption(
      'dartbrew-script',
      help:
          'Path to packages/dartbrew/bin/dartbrew.dart when running from source.',
    )
    ..addOption(
      'azahar',
      help:
          'Path to Azahar emulator executable (forwarded to dartbrew --azahar).',
    )
    ..addOption(
      'ip',
      help: 'Hardware CTR IPv4 address (passed to dartbrew as -d <ip>).',
    )
    ..addFlag(
      'link',
      negatable: false,
      help: 'Use paired dartbrew-link on hardware.',
    )
    ..addOption('host-port', help: 'Port for CTR runtime output on this host.')
    ..addOption(
      'shard',
      defaultsTo: '1/1',
      help: '1-based shard spec "<index>/<count>", e.g. 1/4.',
    )
    ..addOption(
      'batch-size',
      defaultsTo: '40',
      help: 'Maximum number of runnable tests packed into one batch.',
    )
    ..addOption(
      'per-test-timeout',
      defaultsTo: '15',
      help: 'Per-test watchdog timeout in seconds.',
    )
    ..addOption(
      'batch-timeout',
      defaultsTo: '180',
      help: 'Per-batch execution timeout in seconds.',
    )
    ..addOption(
      'build-timeout',
      defaultsTo: '300',
      help:
          'Build/compile budget added to --batch-timeout for CTR runs (seconds).',
    )
    ..addOption(
      'output',
      help: 'Optional path to write the JSON conformance report.',
    )
    ..addFlag(
      'fail-on-stale',
      negatable: false,
      help:
          'Exit non-zero if ctr.status contains stale rules for active suites.',
    )
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage.');

  final ArgResults options;
  try {
    options = parser.parse(arguments);
  } on ArgParserException catch (error) {
    stderr.writeln('${error.message}\n\n$_usage\n${parser.usage}');
    exitCode = 64;
    return;
  }

  if (options.flag('help')) {
    stdout.writeln('$_usage\n\n${parser.usage}');
    return;
  }

  final dartSdkPath = options.option('dart-sdk');
  if (dartSdkPath == null || dartSdkPath.isEmpty) {
    stderr.writeln('Missing --dart-sdk.\n\n$_usage\n${parser.usage}');
    exitCode = 64;
    return;
  }

  final mode = ConformanceMode.parse(options.option('mode')!);
  final environment = ConformanceEnvironment.parse(
    options.option('environment')!,
  );
  final deviceIp = options.option('ip');
  final port = options.option('host-port');
  final dartbrewBin = options.option('dartbrew-bin');
  final dartbrewScript = options.option('dartbrew-script');

  if (environment == ConformanceEnvironment.azahar &&
      mode == ConformanceMode.jit) {
    stderr.writeln('Azahar supports AOT only (--mode jit is not supported).');
    exitCode = 64;
    return;
  }
  if (!options.flag('report-only') &&
      environment != ConformanceEnvironment.host &&
      (dartbrewBin == null || dartbrewBin.isEmpty) &&
      (dartbrewScript == null || dartbrewScript.isEmpty)) {
    stderr.writeln(
      'Either --dartbrew-bin or --dartbrew-script is required for '
      '${environment.name} runs.',
    );
    exitCode = 64;
    return;
  }
  if (deviceIp != null && deviceIp.isNotEmpty) {
    if (environment != ConformanceEnvironment.hardware) {
      stderr.writeln('--ip can only be used with --environment hardware.');
      exitCode = 64;
      return;
    }
    if (!isValidIpv4(deviceIp)) {
      stderr.writeln(
        'Invalid --ip "$deviceIp" (expected dotted-decimal IPv4).',
      );
      exitCode = 64;
      return;
    }
  }

  final shardRaw = options.option('shard')!;
  final shardParts = shardRaw.split('/');
  final int? shardIndex = shardParts.length == 2
      ? int.tryParse(shardParts[0])
      : null;
  final int? shardCount = shardParts.length == 2
      ? int.tryParse(shardParts[1])
      : null;
  final batchSize = int.tryParse(options.option('batch-size')!);
  final perTestSeconds = int.tryParse(options.option('per-test-timeout')!);
  final batchSeconds = int.tryParse(options.option('batch-timeout')!);
  final buildSeconds = int.tryParse(options.option('build-timeout')!);
  final int? hostPort;
  if (port == null) {
    hostPort = null;
  } else {
    hostPort = int.tryParse(port);
    if (hostPort == null || hostPort < 1 || hostPort > 65535) {
      stderr.writeln('Invalid --host-port "$port" (expected 1..65535).');
      exitCode = 64;
      return;
    }
  }

  if (shardIndex == null ||
      shardCount == null ||
      shardCount < 1 ||
      shardIndex < 1 ||
      shardIndex > shardCount) {
    stderr.writeln('Invalid --shard "$shardRaw" (expected <index>/<count>).');
    exitCode = 64;
    return;
  }
  if (batchSize == null || batchSize < 1 || batchSize > maxBatchSize) {
    stderr.writeln('Invalid --batch-size (expected 1..$maxBatchSize).');
    exitCode = 64;
    return;
  }
  if (perTestSeconds == null ||
      perTestSeconds < 1 ||
      perTestSeconds > maxPerTestTimeoutSeconds) {
    stderr.writeln(
      'Invalid --per-test-timeout (expected 1..$maxPerTestTimeoutSeconds).',
    );
    exitCode = 64;
    return;
  }
  if (batchSeconds == null ||
      batchSeconds < 1 ||
      batchSeconds > maxBatchTimeoutSeconds) {
    stderr.writeln(
      'Invalid --batch-timeout (expected 1..$maxBatchTimeoutSeconds).',
    );
    exitCode = 64;
    return;
  }
  if (buildSeconds == null ||
      buildSeconds < 1 ||
      buildSeconds > maxBatchTimeoutSeconds) {
    stderr.writeln(
      'Invalid --build-timeout (expected 1..$maxBatchTimeoutSeconds).',
    );
    exitCode = 64;
    return;
  }

  final inventoryPath = options.option('public-api-inventory');
  if (inventoryPath != null) {
    if (inventoryPath.trim().isEmpty) {
      stderr.writeln('Invalid --public-api-inventory (must not be empty).');
      exitCode = 64;
      return;
    }
    try {
      final inventoryText = await readBoundedTextFile(File(inventoryPath));
      final inventory = PublicApiInventory.parse(inventoryText);
      final sdkDir = Directory(dartSdkPath);
      if (!await sdkDir.exists()) {
        throw FileSystemException(
          'Dart SDK directory does not exist',
          dartSdkPath,
        );
      }
      final canonicalSdk = await sdkDir.resolveSymbolicLinks();
      final librariesJsonFile = File(
        p.join(canonicalSdk, 'sdk', 'lib', 'libraries.json'),
      );
      if (!await librariesJsonFile.exists()) {
        throw FileSystemException(
          'SDK libraries.json was not found',
          librariesJsonFile.path,
        );
      }
      final resolvedLibrariesJson = await librariesJsonFile
          .resolveSymbolicLinks();
      if (!isWithinDirectory(canonicalSdk, resolvedLibrariesJson)) {
        throw FormatException(
          'Refusing sdk/lib/libraries.json outside --dart-sdk root: '
          '$resolvedLibrariesJson',
        );
      }
      final librariesJsonText = await readBoundedTextFile(
        File(resolvedLibrariesJson),
      );
      final drift = inventory.reconcileWithSdkLibrariesJson(librariesJsonText);
      if (drift.isNotEmpty) {
        for (final issue in drift) {
          stderr.writeln('PUBLIC API INVENTORY DRIFT: $issue');
        }
        exitCode = 65;
        return;
      }
    } on FormatException catch (error) {
      stderr.writeln('Public API inventory error: ${error.message}');
      exitCode = 65;
      return;
    } on FileSystemException catch (error) {
      stderr.writeln(
        'Public API inventory filesystem error: ${error.message} '
        '(${error.path ?? ''})',
      );
      exitCode = 78;
      return;
    }
  }

  final config = ConformanceRunConfig(
    dartSdk: Directory(dartSdkPath),
    suites: options.multiOption('suite'),
    mode: mode,
    environment: environment,
    statusFilePath: options.option('status-file'),
    inventoryPath: options.option('inventory'),
    reportOnly: options.flag('report-only'),
    progressFile: options.option('progress') == null
        ? null
        : File(options.option('progress')!),
    resumeFrom: options.option('resume-from') == null
        ? null
        : File(options.option('resume-from')!),
    ctrSdkPath: options.option('ctr-sdk'),
    dartbrewExecutable: dartbrewBin,
    dartbrewScript: dartbrewScript,
    azaharPath: options.option('azahar'),
    deviceIp: deviceIp,
    paired: options.flag('link'),
    hostPort: hostPort,
    shardIndex: shardIndex,
    shardCount: shardCount,
    batchSize: batchSize,
    perTestTimeout: Duration(seconds: perTestSeconds),
    batchTimeout: Duration(seconds: batchSeconds),
    buildTimeout: Duration(seconds: buildSeconds),
  );

  final ConformanceReport report;
  try {
    report = await ConformanceRunner().run(config);
  } on FormatException catch (error) {
    stderr.writeln('Configuration error: ${error.message}');
    exitCode = 65;
    return;
  } on FileSystemException catch (error) {
    stderr.writeln('Filesystem error: ${error.message} (${error.path ?? ''})');
    exitCode = 78;
    return;
  } on ConformanceInfrastructureException catch (error) {
    stderr.writeln(error.message);
    exitCode = 2;
    return;
  }

  final outputPath = options.option('output');
  if (outputPath != null && outputPath.isNotEmpty) {
    await writeConformanceReport(File(outputPath), report.toJson());
  }

  stdout.writeln(
    'conformance (${report.mode.name}/${report.environment.name} '
    'shard ${report.shardIndex}/${report.shardCount}): '
    'discovered=${report.discoveredCount} runnable=${report.runnableCount} '
    'executed=${report.executedCount} passed=${report.passedCount} '
    'pending=${report.pendingCount} '
    'expected_fail=${report.expectedFailureCount} '
    'unexpected_fail=${report.unexpectedFailureCount} '
    'skipped=${report.skippedCount} stale_rules=${report.staleRules.length}',
  );

  var failed = false;
  if (!report.succeeded) {
    failed = true;
    for (final outcome in report.outcomes) {
      if (!outcome.matched && outcome.actual != ActualOutcome.pending) {
        stderr.writeln(
          'UNEXPECTED ${outcome.actual.wireName}: ${outcome.id}'
          '${outcome.error != null ? ' — ${outcome.error!.split('\n').first}' : ''}',
        );
      }
    }
  }
  if (options.flag('fail-on-stale') && report.staleRules.isNotEmpty) {
    failed = true;
    for (final rule in report.staleRules) {
      stderr.writeln('STALE RULE line ${rule.lineNumber}: ${rule.pattern}');
    }
  }
  if (failed) {
    exitCode = 1;
  }
}

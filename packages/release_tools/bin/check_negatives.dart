import 'dart:io';

import 'package:args/args.dart';
import 'package:dartbrew/native_build.dart' show fileDigest;
import 'package:release_tools/src/conformance/bounded_file.dart';
import 'package:release_tools/src/conformance/models.dart';
import 'package:release_tools/src/conformance/negative_compiler.dart';
import 'package:release_tools/src/conformance/upstream_inventory.dart';

Future<void> main(List<String> arguments) async {
  const requiredOptions = [
    'inventory',
    'dart-sdk',
    'kernel',
    'platform',
    'mode',
    'output',
  ];
  final parser = ArgParser()
    ..addOption('inventory')
    ..addOption('dart-sdk')
    ..addOption('kernel')
    ..addOption('platform')
    ..addOption('mode', allowed: ['aot', 'jit'])
    ..addOption('jobs', defaultsTo: '2')
    ..addOption('output')
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage.');
  final ArgResults args;
  final int jobs;
  try {
    args = parser.parse(arguments);
    if (args.flag('help')) {
      stdout.writeln(parser.usage);
      return;
    }
    for (final key in requiredOptions) {
      final value = args.option(key);
      if (value == null || value.trim().isEmpty) {
        throw FormatException('Missing or empty --$key.');
      }
    }
    final rawJobs = args.option('jobs')!;
    final parsedJobs = int.tryParse(rawJobs);
    if (parsedJobs == null || parsedJobs < 1 || parsedJobs > 8) {
      throw FormatException('Invalid --jobs "$rawJobs" (expected 1..8).');
    }
    jobs = parsedJobs;
  } on FormatException catch (error) {
    stderr.writeln('${error.message}\n${parser.usage}');
    exitCode = 64;
    return;
  }
  final mode = ConformanceMode.parse(args.option('mode')!);
  final inventory = await UpstreamInventory.read(
    File(args.option('inventory')!),
    mode,
  );
  final output = File(args.option('output')!);
  final compiler = File(args.option('kernel')!);
  final platform = File(args.option('platform')!);
  await output.parent.create(recursive: true);
  final progress = File('${output.path}.jsonl').openWrite();
  try {
    final results = await compileNegatives(
      inventory: inventory,
      sdk: Directory(args.option('dart-sdk')!),
      compiler: compiler,
      platform: platform,
      jobs: jobs,
      progress: progress,
    );
    final excluded = results
        .where((r) => r['outcome'] == 'upstream-excluded')
        .length;
    final matched = results
        .where((r) => r['outcome'] == 'compile-error')
        .length;
    final mismatches = results.length - excluded - matched;
    await writeConformanceReport(output, {
      'schema': 1,
      'mode': mode.name,
      'inventorySha256': inventory.digest,
      'kernelSha256': await fileDigest(compiler),
      'platformSha256': await fileDigest(platform),
      'results': results,
    });
    stdout.writeln(
      '${results.length} cases, $matched matched, $excluded upstream exclusions, $mismatches mismatches',
    );
    if (mismatches != 0) exitCode = 1;
  } finally {
    await progress.close();
  }
}

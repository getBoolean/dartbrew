import 'dart:io';

import 'package:args/args.dart';
import 'package:dartbrew/native_build.dart' show fileDigest;
import 'package:release_tools/src/conformance/bounded_file.dart';
import 'package:release_tools/src/conformance/library_probes.dart';
import 'package:release_tools/src/conformance/public_api_inventory.dart';

Future<void> main(List<String> arguments) async {
  const requiredOptions = ['inventory', 'kernel', 'platform', 'output'];
  final parser = ArgParser()
    ..addOption('inventory')
    ..addOption('kernel')
    ..addOption('platform')
    ..addOption('output')
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage.');
  final ArgResults args;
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
  } on FormatException catch (error) {
    stderr.writeln('${error.message}\n${parser.usage}');
    exitCode = 64;
    return;
  }
  final inventory = await readBoundedTextFile(File(args.option('inventory')!));
  final compiler = File(args.option('kernel')!);
  final platform = File(args.option('platform')!);
  final report = await checkLibraries(
    inventory: inventory,
    compiler: compiler,
    platform: platform,
    diagnostic: stderr.writeln,
  );
  await writeConformanceReport(File(args.option('output')!), report);
  final issues = libraryProblems(
    inventory: inventory,
    report: report,
    kernelSha256: await fileDigest(compiler),
    platformSha256: await fileDigest(platform),
  ).toList();
  if (issues.isNotEmpty) {
    stderr.writeln(issues.join('\n'));
    exitCode = 1;
    return;
  }
  final count = PublicApiInventory.parse(inventory).libraries.length;
  stdout.writeln(
    '$count libraries in AOT and JIT passed direct imports, '
    'environment declarations and conditional imports.',
  );
}

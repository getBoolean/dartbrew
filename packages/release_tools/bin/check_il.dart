import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dartbrew/native_build.dart' show fileDigest;
import 'package:release_tools/src/conformance/bounded_file.dart';
import 'package:release_tools/src/conformance/compiler_tool.dart';
import 'package:release_tools/src/conformance/models.dart';
import 'package:release_tools/src/conformance/upstream_inventory.dart';

/// Check the ARM compiler's optimized intermediate language with the pinned
/// SDK's own matchers. The same cases also run as normal Dart on the target.
Future<void> main(List<String> arguments) async {
  const requiredOptions = [
    'inventory',
    'dart-sdk',
    'kernel',
    'snapshot',
    'platform',
    'output',
  ];
  final parser = ArgParser();
  for (final key in requiredOptions) {
    parser.addOption(key);
  }
  parser.addFlag('help', abbr: 'h', negatable: false, help: 'Show usage.');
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
  File file(String key) => File(args.option(key)!).absolute;
  const mode = ConformanceMode.aot;
  final inventory = await UpstreamInventory.read(file('inventory'), mode);
  final sdk = Directory(
    Directory(args.option('dart-sdk')!).resolveSymbolicLinksSync(),
  );
  final kernel = file('kernel');
  final snapshot = file('snapshot');
  final platform = file('platform');
  final dart = File.fromUri(
    sdk.uri.resolve(
      'tools/sdks/dart-sdk/bin/dart${Platform.isWindows ? '.exe' : ''}',
    ),
  );
  final packages =
      '--packages=${sdk.uri.resolve('.dart_tool/package_config.json').toFilePath()}';
  final work = await Directory.systemTemp.createTemp('dartbrew-il-');
  final results = <JsonObject>[];
  try {
    for (final test in inventory.cases.values.where((t) => t.requiresIl)) {
      test.verifiedSource(sdk);
      final index = results.length;
      final dill = '${work.path}/$index.dill';
      final graphs = File('${work.path}/$index.il');
      final assembly = File('${work.path}/$index.S');
      final row = <String, Object?>{'id': test.id};
      results.add(row);
      final steps = [
        (
          'kernel',
          kernel,
          [
            '--aot',
            '--enable-asserts',
            '--platform=${platform.path}',
            packages,
            mode.configurationDefine,
            '--output=$dill',
            test.path,
          ],
        ),
        (
          'snapshot',
          snapshot,
          [
            '--snapshot-kind=app-aot-assembly',
            '--assembly=${assembly.path}',
            '--enable-asserts',
            '--print-flow-graph-optimized',
            '--print-flow-graph-as-json',
            '--print-flow-graph-filter=@pragma',
            '--redirect-isolate-log-to=${graphs.path}',
            dill,
          ],
        ),
        (
          'compare',
          dart,
          [
            packages,
            mode.configurationDefine,
            'pkg/vm/bin/compare_il.dart',
            test.path,
            graphs.path,
          ],
        ),
      ];
      for (final (stage, tool, options) in steps) {
        final result = await runCompilerTool(tool, sdk, options);
        if (result.code != 0 || result.timedOut || result.truncated) {
          row['outcome'] = result.timedOut
              ? 'timeout'
              : result.truncated
              ? 'truncated'
              : 'fail';
          row['stage'] = stage;
          row['diagnostic'] = const LineSplitter()
              .convert(result.output)
              .take(8)
              .join('\n');
          break;
        }
        if (stage == 'snapshot') await assembly.delete();
        if (stage == 'compare') {
          final matches = const LineSplitter()
              .convert(result.stdout)
              .where((line) => line.startsWith('matching IL '))
              .length;
          row['outcome'] = matches > 0 ? 'pass' : 'no-matchers';
          row['matches'] = matches;
          row['graphSha256'] = await fileDigest(graphs);
        }
      }
      stdout.writeln('${results.length} ${row['outcome']} ${test.id}');
    }
    await writeConformanceReport(file('output'), {
      'schema': 1,
      'mode': mode.name,
      'inventorySha256': inventory.digest,
      'kernelSha256': await fileDigest(kernel),
      'snapshotSha256': await fileDigest(snapshot),
      'platformSha256': await fileDigest(platform),
      'results': results,
    });
    if (results.isEmpty || results.any((r) => r['outcome'] != 'pass')) {
      exitCode = 1;
    }
  } finally {
    await work.delete(recursive: true);
  }
}

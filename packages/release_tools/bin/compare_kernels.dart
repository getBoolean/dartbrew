import 'dart:io';

import 'package:args/args.dart';
import 'package:dartbrew/native_build.dart' show fileDigest;
import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/bounded_file.dart';
import 'package:release_tools/src/conformance/kernel_comparison.dart';
import 'package:release_tools/src/conformance/models.dart';
import 'package:release_tools/src/conformance/status_file.dart';
import 'package:release_tools/src/conformance/upstream_inventory.dart';

Future<void> main(List<String> arguments) async {
  const requiredOptions = [
    'inventory',
    'status-file',
    'dart-sdk',
    'reference-sdk',
    'kernel',
    'platform',
    'mode',
    'output',
  ];
  final parser = ArgParser()
    ..addOption('inventory')
    ..addOption('status-file')
    ..addOption('dart-sdk')
    ..addOption('reference-sdk')
    ..addOption('kernel')
    ..addOption('platform')
    ..addOption('mode', allowed: ['aot', 'jit'])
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
  final mode = ConformanceMode.parse(args.option('mode')!);
  final source = Directory(args.option('dart-sdk')!).absolute;
  final stock = Directory(args.option('reference-sdk')!).absolute;
  File member(String name) => File(p.join(stock.path, name));
  final revision = (await readBoundedTextFile(member('revision'))).trim();
  if (revision != pinnedDartRevision) {
    throw FormatException(
      'Expected reference SDK $pinnedDartRevision, got $revision',
    );
  }
  final inventory = await UpstreamInventory.read(
    File(args.option('inventory')!),
    mode,
  );
  final text = await readBoundedTextFile(File(args.option('status-file')!));
  final programs = consolePrograms(inventory, source, StatusFile.parse(text));
  final kernel = File(args.option('kernel')!);
  final platform = File(args.option('platform')!);
  final runtime = member(
    'bin/dartaotruntime${Platform.isWindows ? '.exe' : ''}',
  );
  final snapshot = member('bin/snapshots/gen_kernel_aot.dart.snapshot');
  final base = member('lib/_internal/vm_platform_strong.dill');
  final report = <String, Object?>{
    'schema': 1,
    'mode': mode.name,
    'environment': 'hardware',
    'inventorySha256': inventory.digest,
    'statusSha256': normalizedTextDigest(text),
    'kernelSha256': await fileDigest(kernel),
    'platformSha256': await fileDigest(platform),
    'referenceRevision': revision,
    'referenceRuntimeSha256': await fileDigest(runtime),
    'referenceCompilerSha256': await fileDigest(snapshot),
    'referencePlatformSha256': await fileDigest(base),
  };
  var last = 0;
  final rows = await compareKernels(
    programs: programs,
    mode: mode,
    sdk: source,
    kernel: kernel,
    platform: platform,
    referenceRuntime: runtime,
    referenceCompiler: snapshot,
    referencePlatform: base,
    onProgress: (done) {
      if (done - last >= 100 || done == programs.length) {
        stdout.writeln('${mode.name} $done/${programs.length}');
        last = done;
      }
    },
  );
  report['results'] = rows;
  await writeConformanceReport(File(args.option('output')!), report);
  var same = 0;
  var built = 0;
  for (final row in rows) {
    final ctr = row['ctr']! as JsonObject;
    final stock = row['stock']! as JsonObject;
    if (ctr['exitCode'] == stock['exitCode'] &&
        ctr['outcome'] == stock['outcome']) {
      same++;
      if (ctr['outcome'] == 'compiled') built++;
    }
  }
  stdout.writeln(
    '${rows.length} selected, $same equal outcomes, $built compiled on both',
  );
  if (built != rows.length || rows.isEmpty) exitCode = 1;
}

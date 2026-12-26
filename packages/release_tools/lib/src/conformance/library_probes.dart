import 'dart:io';

import 'package:dartbrew/native_build.dart' show fileDigest;
import 'package:path/path.dart' as p;

import 'bounded_file.dart' show normalizedTextDigest;
import 'compiler_tool.dart';
import 'models.dart';
import 'negative_compiler.dart';
import 'public_api_inventory.dart';
import 'upstream_inventory.dart';

bool _available(PublicLibraryEntry library) =>
    library.failureMode != LibraryFailureMode.importTime;

/// Check both ways a package can select an implementation. Evaluating a const
/// list forces the front end to check the assertions even without running it.
String declarationProbe(PublicApiInventory api) {
  final source = StringBuffer();
  final checks = StringBuffer();
  for (final (i, entry) in api.libraries.indexed) {
    final key = 'dart.library.${entry.library.substring(5)}';
    source.writeln("import 'absent.dart' if ($key) 'present.dart' as p$i;");
    checks.writeln(
      "Check(${_available(entry)}, bool.fromEnvironment('$key'), p$i.value),",
    );
  }
  return '''
$source
class Check {
  const Check(bool expected, bool declared, bool selected)
      : assert(expected == declared), assert(expected == selected);
}
const checks = <Check>[
$checks
];
void main() => print(checks.length);
''';
}

/// A crash, broken platform or unrelated compile error cannot demonstrate
/// that a library is deliberately unavailable.
String importOutcome(
  String library,
  CompilerResult result, {
  required bool hasKernel,
}) {
  if (result.timedOut || result.truncated) return 'failed';
  final errors = compilerErrors(result.output);
  if (result.code == 0 && errors.isEmpty && hasKernel) return 'accepted';
  if (result.code == 254 &&
      errors.length == 1 &&
      errors.single ==
          (
            path: 'probe.dart',
            line: 1,
            column: 8,
            message:
                "Dart library '$library' is not available on this platform.",
          ) &&
      !RegExp(
        r'Unhandled exception|Compilation crashed|Internal problem',
      ).hasMatch(result.output)) {
    return 'rejected';
  }
  return 'failed';
}

Future<JsonObject> checkLibraries({
  required String inventory,
  required File compiler,
  required File platform,
  required void Function(String message) diagnostic,
}) async {
  final api = PublicApiInventory.parse(inventory);
  final report = <String, Object?>{
    'schema': 1,
    'apiSha256': normalizedTextDigest(inventory),
    'kernelSha256': await fileDigest(compiler),
    'platformSha256': await fileDigest(platform),
  };
  final root = await Directory.systemTemp.createTemp('ctr-library-');
  File file(String name) => File(p.join(root.path, name));
  try {
    await file('present.dart').writeAsString('const value = true;\n');
    await file('absent.dart').writeAsString('const value = false;\n');
    final kernel = file('probe.dill');
    for (final mode in ConformanceMode.values) {
      Future<CompilerResult> compile(String source) async {
        if (await kernel.exists()) await kernel.delete();
        await file('probe.dart').writeAsString(source);
        return runCompilerTool(compiler, root, [
          '--enable-asserts',
          if (mode == ConformanceMode.aot) '--aot',
          '--platform=${platform.absolute.path}',
          '--output=probe.dill',
          'probe.dart',
        ]);
      }

      Future<bool> hasKernel() async =>
          await kernel.exists() && await kernel.length() > 0;
      final imports = <String, String>{};
      for (final entry in api.libraries) {
        final library = entry.library;
        final result = await compile(
          "import '$library' as tested;\nvoid main() {}\n",
        );
        final outcome = importOutcome(
          library,
          result,
          hasKernel: await hasKernel(),
        );
        imports[library] = outcome;
        if (outcome != (_available(entry) ? 'accepted' : 'rejected')) {
          diagnostic(
            '${mode.name} $library $outcome (exit ${result.code})\n${result.output}',
          );
        }
      }
      final result = await compile(declarationProbe(api));
      final pass =
          !result.timedOut &&
          !result.truncated &&
          result.code == 0 &&
          compilerErrors(result.output).isEmpty &&
          await hasKernel();
      if (!pass) {
        diagnostic(
          '${mode.name} declarations (exit ${result.code})\n${result.output}',
        );
      }
      report[mode.name] = {
        'imports': imports,
        'declarations': pass ? 'pass' : 'failed',
      };
    }
    return report;
  } finally {
    await root.delete(recursive: true);
  }
}

Iterable<String> libraryProblems({
  required String inventory,
  required JsonObject report,
  required String kernelSha256,
  required String platformSha256,
}) sync* {
  final api = PublicApiInventory.parse(inventory);
  if (report['schema'] != 1 ||
      report['apiSha256'] != normalizedTextDigest(inventory) ||
      report['kernelSha256'] != kernelSha256 ||
      report['platformSha256'] != platformSha256) {
    yield 'Library probes use a different inventory, compiler or platform';
  }
  for (final mode in ConformanceMode.values) {
    final row = report[mode.name];
    if (row is! JsonObject || row['imports'] is! JsonObject) {
      yield 'Missing ${mode.name} library probes';
      continue;
    }
    if (row['declarations'] != 'pass') {
      yield 'Failed ${mode.name} library declarations or conditional imports';
    }
    final imports = row['imports']! as JsonObject;
    if (imports.length != api.libraries.length) {
      yield 'Incorrect ${mode.name} library count';
    }
    for (final entry in api.libraries) {
      final expected = _available(entry) ? 'accepted' : 'rejected';
      if (imports[entry.library] != expected) {
        yield '${mode.name} ${entry.library} import should be $expected';
      }
    }
  }
}

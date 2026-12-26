import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'compiler_tool.dart';
import 'models.dart';
import 'upstream_inventory.dart';

/// A failure to launch the compiler, an unresolved import or a compiler crash
/// must not satisfy an expected source error.
final _diagnostic = RegExp(r'^(.+?\.dart):(\d+):(\d+): Error: (.*)$');
final _infrastructure = RegExp(
  r"Couldn't resolve the package|Error when reading|Not found: |"
  // Constant evaluation can report "Context: Unhandled exception: …".
  r'Internal problem|(?<!: Context: )Unhandled exception|Compilation crashed',
);
final _unavailableLibrary = RegExp(
  r"Dart library '[^'\r\n]+' is not available on this platform",
);

typedef Diagnostic = ({String path, int line, int column, String message});

List<Diagnostic> compilerErrors(String output) => [
  for (final raw in const LineSplitter().convert(output))
    if (_diagnostic.firstMatch(raw) case final Match match)
      (
        path: p.posix.normalize(match[1]!.replaceAll('\\', '/')),
        line: int.parse(match[2]!),
        column: int.parse(match[3]!),
        message: match[4]!,
      ),
];

// These pinned cases deliberately reference an absent file. A missing
// dependency anywhere else remains a setup failure, including other imports
// in the same directory or the same program.
const _missingReferences = {
  'co19/Language/Libraries_and_Scripts/Exports/invalid_uri_t02':
      'IntentionallyMissingFile',
  'co19/Language/Libraries_and_Scripts/Imports/invalid_uri_deferred_t02':
      'IntentionallyMissingFile.dart',
  'co19/Language/Libraries_and_Scripts/Imports/invalid_uri_t02':
      'IntentionallyMissingFile.dart',
  'co19/Language/Libraries_and_Scripts/Parts/syntax_t06':
      'IntentionallyMissingFile.dart',
  'co19/LanguageFeatures/Parts-with-imports/grammar_A01_t01':
      'grammar_A01_t01_this_file_does_not_exist.dart',
  'co19/LanguageFeatures/Parts-with-imports/scope_A01_t01': 'not_existing.dart',
  'language/library/library_test/01': 'nonexistent_library.dart',
};

/// An unspecified CFE error still requires the right source and line.
/// Legacy multitests specify only that the expanded variant must fail.
bool matchesNegative(UpstreamCase test, int exitCode, String output) {
  if (exitCode != 254) return false;
  final errors = compilerErrors(output);
  final expected = test.cfeErrors;
  bool matches(JsonObject d, Diagnostic e) =>
      d['path'] == e.path &&
      d['line'] == e.line &&
      (d['message'] == 'unspecified' ||
          (d['column'] == e.column && d['message'] == e.message));

  // Missing SDK libraries count only when the test specifies the exact
  // library, diagnostic and location. A wildcard or unlocated error could
  // otherwise hide a broken platform file.
  final unavailable = _unavailableLibrary.allMatches(output).length;
  if (unavailable != 0) {
    final matched = errors.where(
      (e) =>
          _unavailableLibrary.hasMatch(e.message) &&
          expected.any((d) => d['message'] == e.message && matches(d, e)),
    );
    if (matched.length != unavailable) return false;
  }

  final missing = _missingReferences[test.id];
  if (missing == null) {
    if (_infrastructure.hasMatch(output)) return false;
  } else {
    final path = p.posix.join(p.posix.dirname(test.path), missing);
    final absent = errors.where(
      (e) =>
          e.message == "Error when reading '$path': No such file or directory",
    );
    if (absent.isEmpty ||
        absent.length != _infrastructure.allMatches(output).length) {
      return false;
    }
    if (expected.isEmpty) {
      // The library multitest has no structured diagnostic annotations.
      return test.data['multitest'] == '01' &&
          errors.length == 1 &&
          absent.single.path == test.path &&
          absent.single.line == 8;
    }
    if (!expected.every((d) => absent.any((e) => matches(d, e)))) return false;
  }
  if (expected.isEmpty) {
    return test.data['multitest'] != null &&
        errors.any((e) => e.path == test.path);
  }
  return expected.every((d) => errors.any((e) => matches(d, e))) &&
      errors.every((e) => expected.any((d) => matches(d, e)));
}

/// Compile negative cases on the producer with the actual CTR platform.
/// Each invocation gets a separate entrypoint so imports, part files and
/// duplicate declarations cannot cause a false pass for another case.
Future<List<JsonObject>> compileNegatives({
  required UpstreamInventory inventory,
  required Directory sdk,
  required File compiler,
  required File platform,
  required int jobs,
  required IOSink progress,
}) async {
  if (jobs < 1 || jobs > 8) throw ArgumentError.value(jobs, 'jobs');
  final root = Directory(sdk.resolveSymbolicLinksSync());
  final packageConfig = File.fromUri(
    root.uri.resolve('.dart_tool/package_config.json'),
  );
  for (final file in [packageConfig, compiler, platform]) {
    if (!file.existsSync()) {
      throw FileSystemException('Missing compiler input', file.path);
    }
  }
  final pending = inventory.cases.values
      .where((t) => t.kind == 'compileError')
      .toList();
  final work = await Directory.systemTemp.createTemp('ctr-negative-');
  final results = <JsonObject>[];
  var next = 0;
  var cancelled = false;
  Future<void> worker(int index) async {
    final destination = File(p.join(work.path, 'worker-$index.dill'));
    while (!cancelled && next < pending.length) {
      final test = pending[next++];
      test.verifiedSource(root);
      final flags = test.values('sharedOptions');
      final experiments = test.values('experiments');
      final unsupported = flags
          .where((f) => !f.startsWith('-D') && f != '--enable-asserts')
          .toList();
      // VMOptions for runtime scheduling, optimization, type checks and
      // dispatch cannot affect an invocation that stops at the front end.
      // Preserve each variant and reject any unrecognised compiler options.
      for (final option in test.values('vmOptions')) {
        final normalized = option.replaceAll('_', '-').split('=').first;
        if (!const {
          '--optimization-counter-threshold',
          '--reify-generic-functions',
          '--enable-type-checks',
          '--enable-asserts',
          '--force-switch-dispatch-type',
          '--no-show-internal-names',
        }.contains(normalized)) {
          unsupported.add(option);
        }
      }
      final record = <String, Object?>{'id': test.id};
      if (test.upstreamExclusion case final reason?) {
        record.addAll({'outcome': 'upstream-excluded', 'reason': reason});
      } else if (unsupported.isNotEmpty) {
        record.addAll({'outcome': 'unhandled', 'options': unsupported});
      } else {
        final result = await runCompilerTool(compiler, root, [
          if (inventory.mode == ConformanceMode.aot) '--aot',
          '--enable-asserts',
          '--platform=${platform.absolute.path}',
          '--packages=${packageConfig.path}',
          '--output=${destination.path}',
          if (experiments.isNotEmpty)
            '--enable-experiment=${experiments.join(',')}',
          ...flags.where((flag) => flag.startsWith('-D')),
          test.path,
        ]);
        if (cancelled) return;
        final output = result.output;
        final matched =
            !result.timedOut &&
            !result.truncated &&
            matchesNegative(test, result.code, output);
        record.addAll({
          'outcome': matched
              ? 'compile-error'
              : result.timedOut
              ? 'timeout'
              : 'mismatch',
          'exitCode': result.code,
          if (!matched)
            'diagnostic': output.length > 2048
                ? output.substring(0, 2048)
                : output,
        });
      }
      if (cancelled) return;
      results.add(record);
      progress.writeln(jsonEncode(record));
      if (results.length % 100 == 0) {
        stdout.writeln(
          '${inventory.mode.name} ${results.length}/${pending.length}',
        );
      }
    }
  }

  final workers = List.generate(jobs, worker);
  try {
    await Future.wait(workers);
    // An IOSink is bound until flush completes. Only flush once every
    // producer has finished writing to this shared progress stream.
    await progress.flush();
    final problems = reconcileIds(
      pending.map((t) => t.id),
      results.map((r) => r['id']! as String),
    );
    if (problems.isNotEmpty) throw StateError(problems.join('\n'));
    return results
      ..sort((a, b) => (a['id']! as String).compareTo(b['id']! as String));
  } catch (_) {
    cancelled = true;
    await Future.wait(
      workers.map((future) => future.catchError((Object _) {})),
    );
    rethrow;
  } finally {
    await work.delete(recursive: true);
  }
}

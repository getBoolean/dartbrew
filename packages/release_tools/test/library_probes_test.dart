import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/bounded_file.dart'
    show normalizedTextDigest;
import 'package:release_tools/src/conformance/library_probes.dart';
import 'package:release_tools/src/conformance/public_api_inventory.dart';
import 'package:release_tools/src/conformance/upstream_inventory.dart';
import 'package:test/test.dart';

import 'support/test_folder.dart';

const _inventory = '''
{
  "schema":1, "dart_version":"test", "dart_revision":"rev",
  "libraries":[
    {"library":"dart:core", "status":"supported", "failure_mode":"none", "notes":"core"},
    {"library":"dart:html", "status":"unsupported-by-design", "failure_mode":"import-time", "notes":"web"},
    {"library":"dart:vmservice_io", "status":"unsupported-by-design", "failure_mode":"call-time", "notes":"stub"}
  ]
}
''';

void main() {
  const rejection =
      "probe.dart:1:8: Error: Dart library 'dart:html' is not available on this platform.";
  String attempt(
    String text, {
    int code = 254,
    bool timedOut = false,
    bool truncated = false,
    bool kernel = false,
  }) => importOutcome('dart:html', (
    stdout: '',
    stderr: text,
    output: text,
    code: code,
    timedOut: timedOut,
    truncated: truncated,
  ), hasKernel: kernel);

  test('only a completed successful compilation with output counts', () {
    expect(attempt('', code: 0, kernel: true), 'accepted');
    expect(attempt('', code: 0), 'failed');
    expect(attempt('', code: 0, timedOut: true, kernel: true), 'failed');
    expect(attempt('', code: 0, truncated: true, kernel: true), 'failed');
    expect(attempt(rejection, code: 0, kernel: true), 'failed');
  });

  test('rejection requires the exact unavailable import diagnostic', () {
    expect(attempt('$rejection\r\n'), 'rejected');
    expect(attempt(rejection, code: 255), 'failed');
    expect(attempt(rejection, timedOut: true), 'failed');
    expect(attempt(rejection, truncated: true), 'failed');
    expect(attempt(rejection.replaceFirst('html', 'io')), 'failed');
    expect(attempt(rejection.replaceFirst('1:8', '2:8')), 'failed');
    expect(attempt(rejection.replaceFirst('probe', 'other')), 'failed');
    expect(attempt('$rejection\nprobe.dart:2:1: Error: bad'), 'failed');
    expect(attempt('$rejection\nUnhandled exception:'), 'failed');
    expect(attempt('Error when reading platform'), 'failed');
  });

  test('both capability checks use the import-time policy', () {
    final text = declarationProbe(PublicApiInventory.parse(_inventory));
    expect(text, contains("if (dart.library.html) 'present.dart' as p1"));
    expect(
      text,
      contains(
        "Check(false, bool.fromEnvironment('dart.library.html'), p1.value)",
      ),
    );
    expect(
      text,
      contains(
        "Check(true, bool.fromEnvironment('dart.library.vmservice_io'), p2.value)",
      ),
    );
    expect(text, contains('assert(expected == declared)'));
    expect(text, contains('assert(expected == selected)'));
  });

  JsonObject good() => {
    'schema': 1,
    'apiSha256': normalizedTextDigest(_inventory),
    'kernelSha256': 'compiler',
    'platformSha256': 'platform',
    for (final mode in ['aot', 'jit'])
      mode: {
        'declarations': 'pass',
        'imports': <String, Object?>{
          'dart:core': 'accepted',
          'dart:html': 'rejected',
          'dart:vmservice_io': 'accepted',
        },
      },
  };
  Iterable<String> issues(JsonObject report) => libraryProblems(
    inventory: _inventory,
    report: report,
    kernelSha256: 'compiler',
    platformSha256: 'platform',
  );

  test('binds the report to normalized inventory, compiler and platform', () {
    expect(issues(good()), isEmpty);
    expect(
      normalizedTextDigest(_inventory.replaceAll('\n', '\r\n')),
      normalizedTextDigest(_inventory),
    );
    for (final field in [
      'schema',
      'kernelSha256',
      'apiSha256',
      'platformSha256',
      'aot',
      'jit',
    ]) {
      expect(issues(good()..remove(field)), isNotEmpty, reason: field);
    }
  });

  test('requires complete, exact imports and declarations in each mode', () {
    for (final mode in ['aot', 'jit']) {
      for (final field in ['imports', 'declarations']) {
        final report = good();
        (report[mode]! as JsonObject).remove(field);
        expect(issues(report), isNotEmpty);
      }
      for (final library in [
        'dart:core',
        'dart:html',
        'dart:vmservice_io',
        'dart:bogus',
      ]) {
        final report = good();
        final row = report[mode]! as JsonObject;
        final imports = row['imports']! as JsonObject;
        imports[library] = library == 'dart:html' ? 'accepted' : 'rejected';
        expect(issues(report), isNotEmpty, reason: '$mode $library');
        imports.remove('dart:core');
        imports['dart:bogus'] = 'accepted';
        expect(issues(report), isNotEmpty);
      }
    }
  });

  test('checkLibraries executes AOT and JIT import and declaration probes and '
      'deletes stale probe.dill between runs', () async {
    final root = testFolder('library-probes-');
    final platform = File(p.join(root.path, 'platform.dill'))
      ..writeAsStringSync('platform');
    final compilerSrc = File(p.join(root.path, 'fake_probe_compiler.dart'))
      ..writeAsStringSync(r'''
import 'dart:io';

void main(List<String> args) {
  final isAot = args.contains('--aot');
  final source = File('probe.dart').readAsStringSync();
  final output = File('probe.dill');
  if (source.contains("import 'dart:html' as tested;")) {
    stderr.writeln(
      "probe.dart:1:8: Error: Dart library 'dart:html' is not available on this platform.",
    );
    exit(254);
  }
  if (source.contains('class Check')) {
    if (!source.contains("Check(false, bool.fromEnvironment('dart.library.html'), p1.value)") ||
        !source.contains("Check(true, bool.fromEnvironment('dart.library.vmservice_io'), p2.value)")) {
      stderr.writeln('unexpected declaration probe');
      exit(254);
    }
    output.writeAsStringSync(isAot ? 'aot-decl' : 'jit-decl');
    return;
  }
  output.writeAsStringSync('dill');
}
''');
    final compiler = File(
      p.join(
        root.path,
        'fake_probe_compiler${Platform.isWindows ? '.exe' : ''}',
      ),
    );
    final compileRes = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      compilerSrc.path,
      '-o',
      compiler.path,
    ]);
    expect(
      compileRes.exitCode,
      0,
      reason: '${compileRes.stdout}${compileRes.stderr}',
    );

    final diagnostics = <String>[];
    final report = await checkLibraries(
      inventory: _inventory,
      compiler: compiler,
      platform: platform,
      diagnostic: diagnostics.add,
    );
    expect(diagnostics, isEmpty);
    expect(report['schema'], 1);
    for (final mode in ['aot', 'jit']) {
      final modeReport = report[mode]! as JsonObject;
      expect(modeReport['declarations'], 'pass');
      expect(modeReport['imports'], {
        'dart:core': 'accepted',
        'dart:html': 'rejected',
        'dart:vmservice_io': 'accepted',
      });
    }

    // Prove stale probe.dill is deleted before each invocation: first import
    // writes probe.dill, second exits 0 without writing probe.dill.
    final staleSrc = File(p.join(root.path, 'stale_probe_compiler.dart'))
      ..writeAsStringSync(r'''
import 'dart:io';

void main(List<String> args) {
  final source = File('probe.dart').readAsStringSync();
  if (source.contains("import 'dart:core' as tested;")) {
    File('probe.dill').writeAsStringSync('previous');
    return;
  }
  // Exit 0 without writing probe.dill; if stale file were kept, this would
  // be misreported as accepted.
}
''');
    final staleCompiler = File(
      p.join(
        root.path,
        'stale_probe_compiler${Platform.isWindows ? '.exe' : ''}',
      ),
    );
    final staleRes = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      staleSrc.path,
      '-o',
      staleCompiler.path,
    ]);
    expect(
      staleRes.exitCode,
      0,
      reason: '${staleRes.stdout}${staleRes.stderr}',
    );

    final staleReport = await checkLibraries(
      inventory: _inventory,
      compiler: staleCompiler,
      platform: platform,
      diagnostic: (_) {},
    );
    for (final mode in ['aot', 'jit']) {
      final modeReport = staleReport[mode]! as JsonObject;
      expect(modeReport['declarations'], 'failed');
      expect(modeReport['imports'], {
        'dart:core': 'accepted',
        'dart:html': 'failed',
        'dart:vmservice_io': 'failed',
      });
    }
  });
}

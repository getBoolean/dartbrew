import 'package:release_tools/src/conformance/bounded_file.dart'
    show normalizedTextDigest;
import 'package:release_tools/src/conformance/library_probes.dart';
import 'package:release_tools/src/conformance/public_api_inventory.dart';
import 'package:release_tools/src/conformance/upstream_inventory.dart';
import 'package:test/test.dart';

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
}

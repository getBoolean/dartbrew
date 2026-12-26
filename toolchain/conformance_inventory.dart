// Run with the pinned SDK checkout as the working directory and its
// .dart_tool/package_config.json. Keep SDK-internal imports out of dartbrew.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:test_runner/src/co19_test_config.dart';
import 'package:test_runner/src/expectation_set.dart';
import 'package:test_runner/src/options.dart';
import 'package:test_runner/src/path.dart';
import 'package:test_runner/src/repository.dart';
import 'package:test_runner/src/test_suite.dart';

const suites = <String>[
  'corelib',
  'language',
  'lib',
  'standalone/io',
  'ffi',
  'vm/dart',
  'co19',
];

// Use findTests, before the test runner filters static errors, requirements,
// skips and known failures. Let the SDK itself expand legacy multitests.
void main(List<String> arguments) {
  if (arguments.length != 2 || !const ['aot', 'jit'].contains(arguments[0])) {
    throw ArgumentError('Expected <aot|jit> <output.json[.gz]>');
  }
  Repository.uri = Directory.current.uri;
  final mode = arguments.first;
  final aot = mode == 'aot';
  final config = OptionsParser().parse([
    '--list',
    '--system=ctr',
    '-m',
    'release',
    '-a',
    'arm',
    '-c',
    aot ? 'dartkp' : 'dartk',
    '-r',
    aot ? 'dart_precompiled' : 'vm',
    '--enable-asserts',
    ...suites.map((s) => s.split('/').first),
  ]).single;
  final manifest = jsonDecode(File('.git/ctr-source.json').readAsStringSync());
  final co19 = RegExp(r'"co19_rev":\s*"([a-f0-9]{40})"')
      .firstMatch(File('DEPS').readAsStringSync())
      ?.group(1);
  if (co19 == null) throw StateError('Missing co19 revision in SDK DEPS');
  final cases = <String, Map<String, Object?>>{};
  final sources = <String, String>{};
  const maxInputBytes = 4 * 1024 * 1024;
  final root = Directory.current.resolveSymbolicLinksSync();
  String containedPath(String rawPath, String label) {
    final resolved = File(rawPath).resolveSymbolicLinksSync();
    final relative = Path(resolved).relativeTo(Path(root));
    if (relative.isAbsolute || relative.toString().startsWith('..')) {
      throw FormatException('$label escapes SDK checkout: $rawPath');
    }
    return resolved;
  }

  String digest(String path) => sources.putIfAbsent(path, () {
    final file = File(path);
    final stat = file.statSync();
    if (stat.type != FileSystemEntityType.file || stat.size > maxInputBytes) {
      throw FormatException('Invalid or oversized input file: $path');
    }
    final raf = file.openSync(mode: FileMode.read);
    try {
      final bytes = BytesBuilder(copy: false);
      final buffer = Uint8List(65536);
      while (true) {
        final count = raf.readIntoSync(buffer);
        if (count == 0) break;
        if (bytes.length + count > maxInputBytes) {
          throw FormatException('Oversized input file while reading: $path');
        }
        bytes.add(Uint8List.fromList(Uint8List.sublistView(buffer, 0, count)));
      }
      return sha256.convert(bytes.takeBytes()).toString();
    } finally {
      raf.closeSync();
    }
  });
  for (final selector in suites) {
    final name = selector.split('/').first;
    final suite = name == 'co19'
        ? Co19TestSuite(config, name)
        : StandardTestSuite.forDirectory(
            config,
            Path(name == 'vm' ? 'runtime/tests/vm' : 'tests/$name'),
            null,
          );
    final status = ExpectationSet.read([
      for (final path in suite.statusFilePaths)
        if (File(path).existsSync()) path,
    ], config);
    final before = cases.length;
    for (final file in suite.findTests()) {
      final base = '$name/${file.name}';
      if (!base.startsWith('$selector/')) continue;
      final options = suite.getVmOptions(file);
      if (options.isEmpty) throw StateError('No VM variants for $base');
      final expectations =
          status.expectations(file.name).map((e) => e.toString()).toList()
            ..sort();
      for (var i = 0; i < options.length; i++) {
        final id = options.length == 1 ? base : '$base/$i';
        if (cases.containsKey(id)) throw StateError('Duplicate $id');
        cases[id] = {
          'id': id,
          'suite': selector,
          'path': file.path.toString(),
          'origin': file.originPath.toString(),
          'sourceSha256': digest(
            containedPath(file.path.toNativePath(), 'Test source'),
          ),
          'expected': expectations,
          'kind':
              file.hasSyntaxError ||
                  file.hasCompileError ||
                  file.expectedErrors.any(
                    (e) => e.source.marker == 'cfe' && !e.isWarning,
                  )
              ? 'compileError'
              : !file.isRuntimeTest
              ? 'otherFrontEnd'
              : file.hasRuntimeError
              ? 'runtimeError'
              : file.hasCrash
              ? 'crash'
              : 'pass',
          if (file.multitestKey.isNotEmpty) 'multitest': file.multitestKey,
          if (file.expectedErrors.isNotEmpty)
            'diagnostics': [
              for (final error in file.expectedErrors)
                {
                  'source': error.source.marker,
                  'path': error.path,
                  'line': error.line,
                  'column': error.column,
                  'message': error.message,
                  'warning': error.isWarning,
                },
            ],
          if (options[i].isNotEmpty) 'vmOptions': options[i],
          if (file.sharedOptions.isNotEmpty)
            'sharedOptions': file.sharedOptions,
          if (file.dartOptions.isNotEmpty) 'dartOptions': file.dartOptions,
          if (file.environment.isNotEmpty) 'environment': file.environment,
          if (file.packages != null) 'packages': file.packages,
          if (file.experiments.isNotEmpty) 'experiments': file.experiments,
          if (file.requirements.isNotEmpty)
            'requirements': file.requirements.map((f) => f.name).toList(),
          if (file.sharedObjects.isNotEmpty)
            'sharedObjects': file.sharedObjects,
          if (file.otherResources.isNotEmpty) ...{
            'resources': file.otherResources,
            'resourceSha256': {
              for (final name in file.otherResources)
                name: () {
                  if (name.isEmpty ||
                      name.startsWith('/') ||
                      name.contains(r'\') ||
                      name.contains(':') ||
                      name.contains('\x00') ||
                      name
                          .split('/')
                          .any(
                            (part) =>
                                part.isEmpty || part == '.' || part == '..',
                          )) {
                    throw FormatException('Unsafe resource path: $name');
                  }
                  return digest(
                    containedPath(
                      file.originPath.directoryPath
                          .join(Path(name))
                          .toNativePath(),
                      'Resource $name',
                    ),
                  );
                }(),
            },
          },
          if (file.isVmIntermediateLanguageTest) 'requiresIL': true,
        };
      }
    }
    if (cases.length == before) throw StateError('No cases in $selector');
    stdout.writeln('$mode $selector ${cases.length - before}');
  }
  final ids = cases.keys.toList()..sort();
  final bytes = utf8.encode(
    jsonEncode({
      'schema': 1,
      'mode': mode,
      'sdkRevision': manifest['inputs']['upstream_revision'],
      'co19Revision': co19,
      'architecture': 'arm',
      'system': config.system.name,
      'assertions': true,
      'suites': suites,
      'cases': [for (final id in ids) cases[id]],
    }),
  );
  final output = File(arguments.last);
  output.parent.createSync(recursive: true);
  output.writeAsBytesSync(
    output.path.endsWith('.gz') ? gzip.encode(bytes) : bytes,
  );
}

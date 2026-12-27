import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dartbrew/native_build.dart' show fileDigest;
import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/batch_executor.dart'
    show BoundedStringCollector, pipeDrainTimeout, terminateProcessTree;
import 'package:release_tools/src/conformance/bounded_file.dart'
    show isWithinDirectory, readBoundedBytesSync;
import 'package:release_tools/src/conformance/upstream_inventory.dart';
import 'package:release_tools/src/fixture_receipt.dart';
import 'package:release_tools/src/release_check.dart';

/// Collect observed runs only. A partial run never emits an aggregate pass.
Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption('sdk', help: 'Root of an extracted SDK.')
    ..addOption('output', help: 'New directory for logs and receipts.')
    ..addOption('mode', allowed: ['aot', 'jit'], defaultsTo: 'aot')
    ..addOption(
      'device',
      abbr: 'd',
      defaultsTo: 'azahar',
      help: 'azahar or a paired dartbrew-link console IPv4 address.',
    )
    ..addOption('azahar', help: 'Azahar executable.')
    ..addOption('host-port', help: 'Listener port for the application.')
    ..addOption('llvm-path', help: 'Path to LLVM for the FFIgen fixture.')
    ..addOption(
      'version',
      help: 'Qualification version (defaults to release/preview.json).',
    )
    ..addMultiOption('only', help: 'Comma-separated feature IDs.')
    ..addFlag(
      'external-peer',
      negatable: false,
      help: 'Run network_stack/peer.py separately in the emulator network.',
    )
    ..addFlag('help', abbr: 'h', negatable: false);
  try {
    final options = parser.parse(arguments);
    if (options.flag('help')) {
      stdout.writeln(parser.usage);
      return;
    }
    final sdkOption = options.option('sdk');
    final outputOption = options.option('output');
    if (options.rest.isNotEmpty ||
        sdkOption == null ||
        sdkOption.trim().isEmpty ||
        outputOption == null ||
        outputOption.trim().isEmpty) {
      throw const FormatException('Expected non-empty --sdk and --output');
    }
    final repo = await repositoryRoot();
    final selectedVersion = options.option('version') ?? await previewVersion();
    final inventory = await FeatureInventory.load(selectedVersion);
    final driver = _Fixtures(options, repo);
    final only = options.multiOption('only').toSet();
    final features = only.isEmpty
        ? {
            ...inventory.features,
            if (!driver.azahar) ...['resource_probe', 'scheduling_probe'],
            if (driver.mode == 'jit') 'kernel_uri',
          }
        : only;
    final unknown = features.difference({
      ...inventory.features,
      'kernel_uri',
      'resource_probe',
      'scheduling_probe',
    });
    if (unknown.isNotEmpty) throw FormatException('Unknown fixtures $unknown');
    if ((driver.azahar && driver.mode != 'aot') ||
        (!driver.azahar &&
            InternetAddress.tryParse(driver.device)?.type !=
                InternetAddressType.IPv4) ||
        (only.contains('kernel_uri') && driver.mode != 'jit') ||
        (driver.azahar &&
            only.any(const {'resource_probe', 'scheduling_probe'}.contains))) {
      throw const FormatException('Unsupported device or mode');
    }
    await driver.prepare();
    var failed = false;
    for (final name in features) {
      if (driver.azahar && name == 'hooks_sqlite') {
        driver.record(name, {
          'result': 'not_applicable',
          'reason':
              'Azahar lacks the Luma3DS SVC for the runtime library loader.',
        });
        continue;
      }
      stdout.writeln('Running $name on ${driver.device} (${driver.mode})');
      try {
        final runs = await driver.exercise(name);
        driver.record(name, {'result': 'pass', 'runs': runs});
      } on Object catch (error, trace) {
        stderr.writeln('$name failed. $error');
        driver.record(name, {'result': 'fail', 'error': '$error'});
        driver.log('$name.failure', '$error\n$trace');
        failed = true;
        // A hardware timeout may mean the launcher needs attention. Never
        // attempt a second upload while its state is unknown.
        if (!driver.azahar) break;
      }
    }
    if (failed) exitCode = 1;
  } on FormatException catch (error) {
    stderr.writeln('${error.message}\n${parser.usage}');
    exitCode = 64;
  }
}

const _defines = [
  '-DLABEL=unused',
  '--define=LABEL=ctr',
  '-DEMPTY=',
  '-DEQUALS=x=y',
];
const _lines = LineSplitter();
const _missing = '''
import 'dart:io';
import 'package:test/test.dart';
void main() {
  test('a missing ordinary file', () {
    File('missing-qualification-file.txt').readAsStringSync();
  });
}
''';

class _Fixtures {
  final ArgResults options;
  final String repo;
  final String sdk;
  final String output;
  final String mode;
  final String device;
  final _rows = <String, JsonObject>{};
  final _ids = <Object?>{};
  late final String manifest;
  late final String cli;
  bool get azahar => device == 'azahar';
  String get work => p.join(output, 'work space');
  String get programs => p.join(work, 'test', 'programs');

  _Fixtures(this.options, this.repo)
    : mode = options.option('mode')!,
      device = options.option('device')!,
      sdk = p.absolute(options.option('sdk')!),
      output = p.absolute(options.option('output')!);

  Future<void> prepare() async {
    cli = p.join(sdk, Platform.isWindows ? 'dartbrew.exe' : 'dartbrew');
    if (!File(cli).existsSync()) throw FormatException('Missing $cli');
    manifest = await fileDigest(File(p.join(sdk, 'sdk.json')));
    if (FileSystemEntity.typeSync(output, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FormatException('Output already exists: $output');
    }
    final canonicalOutput = _resolveCanonicalPath(output);
    final copies = <(String, String)>[];
    for (final path in [
      'test/programs',
      'test/projects/snake',
      'packages/dartbrew_channels',
    ]) {
      final source = p.join(repo, p.fromUri(path));
      final canonicalSource = Directory(source).resolveSymbolicLinksSync();
      if (isWithinDirectory(canonicalSource, canonicalOutput)) {
        throw const FormatException('Output inside fixture sources');
      }
      copies.add((canonicalSource, p.join(work, p.fromUri(path))));
    }
    for (final (from, to) in copies) {
      _copy(Directory(from), Directory(to));
    }
  }

  static String _resolveCanonicalPath(String rawPath) {
    var current = p.normalize(p.absolute(rawPath));
    final trailing = <String>[];
    while (FileSystemEntity.typeSync(current, followLinks: false) ==
        FileSystemEntityType.notFound) {
      final parent = p.dirname(current);
      if (parent == current) break;
      trailing.add(p.basename(current));
      current = parent;
    }
    if (FileSystemEntity.typeSync(current, followLinks: false) !=
        FileSystemEntityType.notFound) {
      current = FileSystemEntity.isDirectorySync(current)
          ? Directory(current).resolveSymbolicLinksSync()
          : File(current).resolveSymbolicLinksSync();
    }
    return p.joinAll([current, ...trailing.reversed]);
  }

  void _copy(Directory from, Directory to) {
    to.createSync(recursive: true);
    for (final entry in from.listSync(followLinks: false)) {
      final name = p.basename(entry.path);
      if (const {'.dart_tool', '.git', 'build', '__pycache__'}.contains(name)) {
        continue;
      }
      final dest = p.join(to.path, name);
      if (entry is Directory) {
        _copy(entry, Directory(dest));
      } else if (entry is File) {
        entry.copySync(dest);
      } else {
        throw FormatException(
          'Unexpected link in fixture sources: ${entry.path}',
        );
      }
    }
  }

  void log(String file, String contents) =>
      File(p.join(output, file)).writeAsStringSync(contents);

  void record(String name, JsonObject row) {
    _rows[name] = row;
    log(
      'fixtures.json',
      '${const JsonEncoder.withIndent("  ").convert({'environment': azahar ? 'azahar_aot' : 'console_$mode', 'sdk_manifest_sha256': manifest, 'fixtures': _rows})}\n',
    );
  }

  Future<ProcessResult> _command(
    String label,
    String cwd,
    List<String> args, {
    int? expected = 0,
    String input = '',
  }) async {
    final child = await Process.start(cli, args, workingDirectory: cwd);
    if (input.isNotEmpty) child.stdin.add(utf8.encode(input));
    unawaited(child.stdin.close().catchError((Object _) {}));
    const maxBytes = 8 * 1024 * 1024;
    final stdoutCollector = BoundedStringCollector(
      child.stdout,
      maxBytes: maxBytes,
    );
    final stderrCollector = BoundedStringCollector(
      child.stderr,
      maxBytes: maxBytes,
    );
    var timedOut = false;
    int code;
    try {
      code = await child.exitCode.timeout(const Duration(minutes: 10));
    } on TimeoutException {
      timedOut = true;
      code = await terminateProcessTree(child);
    }
    final stdoutResult = await stdoutCollector.finish(pipeDrainTimeout);
    final stderrResult = await stderrCollector.finish(pipeDrainTimeout);
    final result = ProcessResult(
      child.pid,
      code,
      stdoutResult.text,
      stderrResult.text,
    );
    log('$label.stdout', result.stdout as String);
    log('$label.stderr', result.stderr as String);
    if (timedOut) {
      throw StateError('$label timed out, see $label.stderr');
    }
    if (stdoutResult.truncated || stderrResult.truncated) {
      throw StateError(
        '$label output exceeded $maxBytes bytes, see $label.stderr',
      );
    }
    if (expected != null && result.exitCode != expected) {
      throw StateError(
        '$label exited with ${result.exitCode}, see $label.stderr',
      );
    }
    return result;
  }

  Future<JsonObject> _launch(
    String label,
    String project, {
    String entry = 'bin/main.dart',
    List<String> defines = const [],
    List<String> arguments = const [],
    ({int passed, int failed})? tests,
    String? testPath,
    int expectedExit = 0,
    String input = '',
  }) async {
    final verb = tests == null ? 'run' : 'test';
    final result = await _command(
      label,
      project,
      [
        verb,
        '--verdict',
        '--offline',
        '--mode',
        mode,
        '-d',
        device,
        if (!azahar) '--link',
        if (options.option('azahar') case final path?) ...['--azahar', path],
        if (options.option('host-port') case final port?) ...[
          '--host-port',
          port,
        ],
        ...defines,
        if (tests != null) ...[
          '--run-timeout',
          '360',
          '--reporter',
          'json',
          ?testPath,
        ] else ...[
          '--timeout',
          '360',
          entry,
          ...arguments,
        ],
      ],
      expected: null,
      input: input,
    );
    final dir = Directory(
      p.join(project, '.dart_tool', 'dartbrew', verb, 'ctr', mode),
    );
    if (!File(p.join(dir.path, 'verdict.json')).existsSync()) {
      throw StateError(
        '$label exited with ${result.exitCode} without a verdict, see $label.stderr',
      );
    }
    JsonObject load(String name) =>
        jsonDecode(
              utf8.decode(readBoundedBytesSync(File(p.join(dir.path, name)))),
            )
            as JsonObject;
    final app = dir.listSync().whereType<File>().singleWhere(
      (f) => f.path.endsWith('.3dsx') || f.path.endsWith('.dill'),
    );
    final receipt = fixtureReceipt(
      identity: load('run.json'),
      verdict: load('verdict.json'),
      sdkManifest: manifest,
      artifact: await fileDigest(app),
      mode: mode,
      environment: azahar ? 'azahar' : 'hardware',
      commandExit: result.exitCode,
      output: _lines.convert(result.stdout as String),
      tests: tests,
      expectedExit: expectedExit,
    );
    if (!_ids.add(receipt['run_id'])) {
      throw StateError('Reused run ID in $label');
    }
    if (label == 'platform') {
      if (!_lines.convert(result.stderr as String).contains('stderr line')) {
        throw StateError('Missing stderr output');
      }
      receipt['stderr'] = ['stderr line'];
    }
    log('$label.receipt.json', '${jsonEncode(receipt)}\n');
    return receipt;
  }

  void _expectOutput(JsonObject receipt, List<String> expected) {
    if (jsonEncode(receipt['stdout']) != jsonEncode(expected)) {
      throw StateError(
        'Unexpected output: ${receipt['stdout']} (expected $expected)',
      );
    }
  }

  Future<JsonObject> _network(String project) async {
    Process? peer;
    try {
      if (!options.flag('external-peer')) {
        peer = await Process.start(
          Platform.isWindows ? 'py' : 'python3',
          [
            if (Platform.isWindows) '-3',
            'peer.py',
            azahar ? '127.0.0.1' : device,
            '--timeout',
            '1800',
          ],
          workingDirectory: project,
          mode: ProcessStartMode.inheritStdio,
        );
      }
      final run = await _launch('network_stack', project);
      _expectOutput(run, networkOutput);
      if (peer != null) {
        if (await peer.exitCode.timeout(const Duration(seconds: 15)) != 0) {
          throw StateError('The independent shelf request failed');
        }
        peer = null;
      }
      return run;
    } finally {
      if (peer != null) {
        await terminateProcessTree(peer);
      }
    }
  }

  Future<JsonObject> exercise(String name) async {
    final dir = name == 'snake'
        ? p.join(work, 'test', 'projects', name)
        : p.join(programs, name);
    switch (name) {
      case 'snake':
        const path = snakeTestPath;
        final entry = snakeEntryPoint(console: !azahar);
        final source = File(p.join(dir, p.fromUri(path)));
        final digest = await fileDigest(source);
        if (digest != snakeIoSha256) {
          throw const FormatException('Unexpected snake I/O source');
        }
        final result = await _launch(
          name,
          dir,
          tests: (passed: 2, failed: 0),
          testPath: entry,
        );
        if (digest != await fileDigest(source)) {
          throw StateError('Original test changed during qualification');
        }
        return {
          'test': {
            ...result,
            'test_path': path,
            'entry_point': entry,
            'test_source_sha256': digest,
          },
        };
      case 'standard_input':
        const input = 'café\r\n雪\n';
        final program = await _launch(name, dir, input: input);
        _expectOutput(program, terminalOutput);
        return {
          'program': program,
          'test': await _launch(
            'input_test',
            dir,
            tests: (passed: 1, failed: 0),
            input: input,
          ),
        };
      case 'dartbrew_test':
        return {
          'test': await _launch(name, dir, tests: (passed: 2, failed: 0)),
        };
      case 'created_project_test':
        await _command('create', work, ['create', '--offline', dir]);
        final good = await _launch(name, dir, tests: (passed: 3, failed: 0));
        const missing = 'test/missing_test.dart';
        File(p.join(dir, missing)).writeAsStringSync(_missing);
        final bad = await _launch(
          'missing_file',
          dir,
          tests: (passed: 0, failed: 1),
          testPath: missing,
        );
        if (!reportsMissingFile(bad['errors'])) {
          throw StateError('Missing file was misclassified');
        }
        return {'template': good, 'missing_file': bad};
      case 'package_entry':
        return _package(dir);
      case 'network_stack':
        return {'network': await _network(dir)};
      case 'hooks_sqlite':
        final run = await _launch(name, dir);
        _expectOutput(run, sqliteOutput);
        return {'sqlite': run};
      case 'kernel_uri':
        await _command('child', dir, [
          'compile',
          'kernel',
          '--offline',
          '-o',
          'data/child.dill',
          'bin/child.dart',
        ]);
        final run = await _launch(name, dir);
        _expectOutput(run, kernelOutput);
        return {'kernel': run};
      case 'scheduling_probe':
        final run = await _launch(name, programs, entry: '$name.dart');
        if (!measuredScheduling(run['stdout'])) {
          throw StateError('Scheduling probe out of bounds: ${run['stdout']}');
        }
        return {'probe': run};
      case 'resource_probe':
        final run = await _launch(name, dir);
        final lines = run['stdout']! as List<String>;
        if (!measuredLimits(lines)) {
          throw StateError('Incomplete resource or recovery evidence: $lines');
        }
        return {'probe': run};
      case 'ffigen_libctru':
        await _command('ffigen_pub', dir, ['pub', 'get', '--offline']);
        await _command('bindings', dir, [
          'ffigen',
          if (options.option('llvm-path') case final llvm?) ...[
            '--llvm-path',
            llvm,
          ],
        ]);
    }
    final standalone = File(p.join(programs, '$name.dart')).existsSync();
    final run = await _launch(
      name,
      standalone ? programs : dir,
      entry: standalone ? '$name.dart' : 'bin/main.dart',
      expectedExit: name == 'exit_code' ? 3 : 0,
    );
    final expected = File(
      p.join(repo, 'test', 'expected', '$name.txt'),
    ).readAsLinesSync();
    _expectOutput(run, goldenOutput(name, expected, console: !azahar));
    return {'program': run};
  }

  Future<JsonObject> _package(String dir) async {
    final build = p.join(output, 'compiled');
    await _command('compile', dir, [
      'compile',
      '--mode',
      mode,
      '--offline',
      ..._defines,
      '-o',
      build,
      'bin/main.dart',
    ]);
    final sha = await fileDigest(File(p.join(build, 'application.3dsx')));
    final results = <String, Object?>{'compile_sha256': sha};
    for (final MapEntry(:key, :value) in argumentVariants.entries) {
      final run = await _launch(
        'entry_$key',
        dir,
        defines: _defines,
        arguments: [if (key == 'unicode') '--', ...value],
      );
      _expectOutput(run, packageOutput(value));
      if (run['artifact_sha256'] != sha) {
        throw StateError('Compile/run artifact changed with arguments: $key');
      }
      results[key] = run;
    }
    results['test'] = await _launch(
      'entry_test',
      dir,
      defines: _defines,
      tests: (passed: 2, failed: 0),
    );
    return results;
  }
}

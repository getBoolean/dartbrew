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
import 'package:release_tools/src/qualify_runner.dart';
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
    ..addOption(
      'jobs',
      abbr: 'j',
      defaultsTo: '1',
      help: 'Maximum parallel Azahar workers for -d azahar.',
    )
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
    final jobsText = options.option('jobs')!;
    final jobs = int.tryParse(jobsText);
    if (jobs == null || jobs < 1) {
      throw const FormatException('--jobs must be a positive integer.');
    }
    if (jobs > 1 && !driver.azahar) {
      throw const FormatException(
        '--jobs > 1 is only supported for -d azahar.',
      );
    }
    if (jobs > 1 && options.option('host-port') != null) {
      throw const FormatException(
        '--jobs > 1 cannot be combined with a fixed --host-port.',
      );
    }
    await driver.prepare(jobs: jobs);
    var failed = false;
    Future<void> runFixture(
      String name, {
      Map<String, String>? environment,
      int? hostPort,
    }) async {
      stdout.writeln('Running $name on ${driver.device} (${driver.mode})');
      try {
        final runs = await driver.exercise(
          name,
          environment: environment,
          hostPort: hostPort,
        );
        driver.record(name, {'result': 'pass', 'runs': runs});
      } on Object catch (error, trace) {
        stderr.writeln('$name failed. $error');
        driver.record(name, {'result': 'fail', 'error': '$error'});
        driver.log('$name.failure', '$error\n$trace');
        failed = true;
      }
    }

    if (driver.azahar && jobs > 1) {
      final featureList = features.toList();
      final parallelFeatures = [
        for (final name in featureList)
          if (name != 'network_stack') name,
      ];
      final runNetworkLast = featureList.contains('network_stack');
      final leasedPorts = <int>{};
      final queue = List<String>.from(parallelFeatures);
      var nextIndex = 0;

      Future<void> runWorker(int workerIndex) async {
        final env = driver.workerEnvs[workerIndex];
        while (nextIndex < queue.length) {
          final name = queue[nextIndex++];
          if (name == 'hooks_sqlite') {
            driver.record(name, {
              'result': 'not_applicable',
              'reason':
                  'Azahar lacks the Luma3DS SVC for the runtime library loader.',
            });
            continue;
          }
          final leasedPort = await leaseLoopbackPort(leasedPorts);
          try {
            await runFixture(name, environment: env, hostPort: leasedPort);
          } finally {
            leasedPorts.remove(leasedPort);
          }
        }
      }

      final workerCount = jobs < parallelFeatures.length
          ? jobs
          : parallelFeatures.length;
      await Future.wait([for (var i = 0; i < workerCount; i++) runWorker(i)]);
      if (runNetworkLast) {
        final leasedPort = await leaseLoopbackPort(leasedPorts);
        try {
          await runFixture(
            'network_stack',
            environment: driver.workerEnvs.first,
            hostPort: leasedPort,
          );
        } finally {
          leasedPorts.remove(leasedPort);
        }
      }
    } else {
      final featureList = features.toList();
      _ActivePrebuild? pendingPrebuild;
      try {
        for (var i = 0; i < featureList.length; i++) {
          final name = featureList[i];
          if (pendingPrebuild != null) {
            await pendingPrebuild.waitIgnoringExit();
            pendingPrebuild = null;
          }
          if (driver.azahar && name == 'hooks_sqlite') {
            driver.record(name, {
              'result': 'not_applicable',
              'reason':
                  'Azahar lacks the Luma3DS SVC for the runtime library loader.',
            });
            continue;
          }
          if (!driver.azahar && i + 1 < featureList.length) {
            pendingPrebuild = await driver.startPrebuild(featureList[i + 1]);
          }
          final failedBefore = failed;
          await runFixture(name);
          // A hardware timeout may mean the launcher needs attention. Never
          // attempt a second upload while its state is unknown.
          if (failed && !failedBefore && !driver.azahar) {
            if (pendingPrebuild != null) {
              await pendingPrebuild.terminate();
              pendingPrebuild = null;
            }
            break;
          }
        }
      } finally {
        if (pendingPrebuild != null) {
          await pendingPrebuild.terminate();
        }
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

class _ActivePrebuild {
  final Process process;
  final Future<int> done;

  _ActivePrebuild(this.process, this.done);

  Future<void> waitIgnoringExit() async {
    try {
      await done;
    } on Object {
      // The authoritative launch reports any real build failure.
    }
  }

  Future<void> terminate() async {
    try {
      await terminateProcessTree(process);
    } on Object {
      // Best-effort shutdown when aborting pipelined prebuild.
    }
    await waitIgnoringExit();
  }
}

class _Fixtures {
  final ArgResults options;
  final String repo;
  final String sdk;
  final String output;
  final String mode;
  final String device;
  final _rows = <String, JsonObject>{};
  final _ids = <Object?>{};
  final workerEnvs = <Map<String, String>>[];
  late final String manifest;
  late final String cli;
  bool get azahar => device == 'azahar';
  String get work => p.join(output, 'work space');
  String get programs => p.join(work, 'test', 'programs');
  String get standaloneRoot => p.join(work, 'standalone');

  _Fixtures(this.options, this.repo)
    : mode = options.option('mode')!,
      device = options.option('device')!,
      sdk = p.absolute(options.option('sdk')!),
      output = p.absolute(options.option('output')!);

  Future<void> prepare({required int jobs}) async {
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
    if (azahar && jobs > 1) {
      for (var i = 0; i < jobs; i++) {
        workerEnvs.add(
          prepareAzaharWorkerEnv(
            output: Directory(output),
            workerIndex: i,
            jobs: jobs,
            azaharOption: options.option('azahar'),
          ),
        );
      }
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
    writeFileAtomic(
      p.join(output, 'fixtures.json'),
      '${const JsonEncoder.withIndent("  ").convert({'environment': azahar ? 'azahar_aot' : 'console_$mode', 'sdk_manifest_sha256': manifest, 'fixtures': _rows})}\n',
    );
  }

  String _stageIfStandalone(String name) => stageStandaloneFixture(
    programsRoot: programs,
    standaloneRoot: standaloneRoot,
    name: name,
  ).path;

  Future<_ActivePrebuild?> startPrebuild(String name) async {
    try {
      final standalone = File(p.join(programs, '$name.dart')).existsSync();
      if (standalone) {
        _stageIfStandalone(name);
      }
      final spec = prebuildSpecFor(
        name: name,
        work: work,
        programs: programs,
        standalone: standalone,
        azahar: azahar,
      );
      if (spec == null) return null;
      final args = [
        spec.verb,
        '--build-only',
        '--offline',
        '--mode',
        mode,
        '-d',
        device,
        if (!azahar) '--link',
        if (options.option('host-port') case final port?) ...[
          '--host-port',
          port,
        ],
        ...spec.trailingArgs,
      ];
      final child = await Process.start(
        cli,
        args,
        workingDirectory: spec.project,
      );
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
      final done = () async {
        try {
          int code;
          try {
            code = await child.exitCode.timeout(const Duration(minutes: 10));
          } on TimeoutException {
            code = await terminateProcessTree(child);
          }
          final out = await stdoutCollector.finish(pipeDrainTimeout);
          final err = await stderrCollector.finish(pipeDrainTimeout);
          log('$name.prebuild.stdout', out.text);
          log('$name.prebuild.stderr', err.text);
          return code;
        } on Object {
          return -1;
        }
      }();
      return _ActivePrebuild(child, done);
    } on Object catch (error, trace) {
      try {
        log('$name.prebuild.error', '$error\n$trace');
      } on Object {
        // The authoritative launch reports any real failure.
      }
      return null;
    }
  }

  Future<ProcessResult> _command(
    String label,
    String cwd,
    List<String> args, {
    int? expected = 0,
    String input = '',
    Map<String, String>? environment,
  }) async {
    final child = await Process.start(
      cli,
      args,
      workingDirectory: cwd,
      environment: environment == null
          ? null
          : {...Platform.environment, ...environment},
    );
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
    Map<String, String>? environment,
    int? hostPort,
  }) async {
    final verb = tests == null ? 'run' : 'test';
    final effectivePort = hostPort?.toString() ?? options.option('host-port');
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
        if (effectivePort != null) ...['--host-port', effectivePort],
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
      environment: environment,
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
    final app = dir
        .listSync(followLinks: false)
        .whereType<File>()
        .singleWhere(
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

  Future<JsonObject> _network(
    String project, {
    Map<String, String>? environment,
    int? hostPort,
  }) async {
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
      final run = await _launch(
        'network_stack',
        project,
        environment: environment,
        hostPort: hostPort,
      );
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

  Future<JsonObject> exercise(
    String name, {
    Map<String, String>? environment,
    int? hostPort,
  }) async {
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
          environment: environment,
          hostPort: hostPort,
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
        final program = await _launch(
          name,
          dir,
          input: input,
          environment: environment,
          hostPort: hostPort,
        );
        _expectOutput(program, terminalOutput);
        return {
          'program': program,
          'test': await _launch(
            'input_test',
            dir,
            tests: (passed: 1, failed: 0),
            input: input,
            environment: environment,
            hostPort: hostPort,
          ),
        };
      case 'dartbrew_test':
        return {
          'test': await _launch(
            name,
            dir,
            tests: (passed: 2, failed: 0),
            environment: environment,
            hostPort: hostPort,
          ),
        };
      case 'created_project_test':
        await _command('create', work, [
          'create',
          '--offline',
          dir,
        ], environment: environment);
        final good = await _launch(
          name,
          dir,
          tests: (passed: 3, failed: 0),
          environment: environment,
          hostPort: hostPort,
        );
        const missing = 'test/missing_test.dart';
        File(p.join(dir, missing)).writeAsStringSync(_missing);
        final bad = await _launch(
          'missing_file',
          dir,
          tests: (passed: 0, failed: 1),
          testPath: missing,
          environment: environment,
          hostPort: hostPort,
        );
        if (!reportsMissingFile(bad['errors'])) {
          throw StateError('Missing file was misclassified');
        }
        return {'template': good, 'missing_file': bad};
      case 'package_entry':
        return _package(dir, environment: environment, hostPort: hostPort);
      case 'network_stack':
        return {
          'network': await _network(
            dir,
            environment: environment,
            hostPort: hostPort,
          ),
        };
      case 'hooks_sqlite':
        final run = await _launch(
          name,
          dir,
          environment: environment,
          hostPort: hostPort,
        );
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
        ], environment: environment);
        final run = await _launch(
          name,
          dir,
          environment: environment,
          hostPort: hostPort,
        );
        _expectOutput(run, kernelOutput);
        return {'kernel': run};
      case 'scheduling_probe':
        final projectDir = _stageIfStandalone(name);
        final run = await _launch(
          name,
          projectDir,
          entry: '$name.dart',
          environment: environment,
          hostPort: hostPort,
        );
        if (!measuredScheduling(run['stdout'])) {
          throw StateError('Scheduling probe out of bounds: ${run['stdout']}');
        }
        return {'probe': run};
      case 'resource_probe':
        final run = await _launch(
          name,
          dir,
          environment: environment,
          hostPort: hostPort,
        );
        final lines = run['stdout']! as List<String>;
        if (!measuredLimits(lines)) {
          throw StateError('Incomplete resource or recovery evidence: $lines');
        }
        return {'probe': run};
      case 'ffigen_libctru':
        await _command('ffigen_pub', dir, [
          'pub',
          'get',
          '--offline',
        ], environment: environment);
        await _command('bindings', dir, [
          'ffigen',
          if (options.option('llvm-path') case final llvm?) ...[
            '--llvm-path',
            llvm,
          ],
        ], environment: environment);
    }
    final standalone = File(p.join(programs, '$name.dart')).existsSync();
    final projectDir = standalone ? _stageIfStandalone(name) : dir;
    final run = await _launch(
      name,
      projectDir,
      entry: standalone ? '$name.dart' : 'bin/main.dart',
      expectedExit: name == 'exit_code' ? 3 : 0,
      environment: environment,
      hostPort: hostPort,
    );
    final expected = File(
      p.join(repo, 'test', 'expected', '$name.txt'),
    ).readAsLinesSync();
    _expectOutput(run, goldenOutput(name, expected, console: !azahar));
    return {'program': run};
  }

  Future<JsonObject> _package(
    String dir, {
    Map<String, String>? environment,
    int? hostPort,
  }) async {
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
    ], environment: environment);
    final sha = await fileDigest(File(p.join(build, 'application.3dsx')));
    final results = <String, Object?>{'compile_sha256': sha};
    for (final MapEntry(:key, :value) in argumentVariants.entries) {
      final run = await _launch(
        'entry_$key',
        dir,
        defines: _defines,
        arguments: [if (key == 'unicode') '--', ...value],
        environment: environment,
        hostPort: hostPort,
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
      environment: environment,
      hostPort: hostPort,
    );
    return results;
  }
}

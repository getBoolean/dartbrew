import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/qualify_runner.dart';
import 'package:test/test.dart';

const _emptyObjSha =
    '44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a';

Directory _tempDir(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

File _fakeAzaharExe(Directory parent) {
  final dir = Directory(p.join(parent.path, 'emu-bin'))..createSync();
  return File(p.join(dir.path, Platform.isWindows ? 'azahar.exe' : 'azahar'))
    ..writeAsStringSync('stub');
}

Future<String> _compileFakeCli(Directory sdkDir) async {
  final source = File(p.join(sdkDir.path, 'fake_cli.dart'))
    ..writeAsStringSync(r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

void main(List<String> args) async {
  final logDir = Platform.environment['FAKE_CLI_LOG_DIR']!;
  final sdmc = Platform.environment['DARTBREW_AZAHAR_SDMC'] ?? '';
  final isBuildOnly = args.contains('--build-only');
  final verb = args.first;
  String? port;
  for (var i = 0; i < args.length - 1; i++) {
    if (args[i] == '--host-port') port = args[i + 1];
  }
  final mode = args[args.indexOf('--mode') + 1];
  final fixture = args.last.endsWith('.dart') && !args.last.endsWith('bin/main.dart')
      ? args.last.split(RegExp(r'[/\\]')).last.replaceFirst('.dart', '')
      : Directory.current.uri.pathSegments.where((s) => s.isNotEmpty).last;
  final eventBase = {
    'pid': pid,
    'verb': verb,
    'fixture': fixture,
    'build_only': isBuildOnly,
    'port': port,
    'sdmc': sdmc,
    'cwd': Directory.current.path,
  };
  final logPath = '$logDir/$fixture-$isBuildOnly-$pid.jsonl';
  void log(String phase) {
    File(logPath).writeAsStringSync(
      '${jsonEncode({...eventBase, 'phase': phase, 'ts': DateTime.now().microsecondsSinceEpoch})}\n',
      mode: FileMode.append,
      flush: true,
    );
  }
  log('start');
  final coordPortText = Platform.environment['FAKE_CLI_COORD_PORT'];
  if (coordPortText != null) {
    Socket? coord;
    try {
      coord = await Socket.connect(
        InternetAddress.loopbackIPv4,
        int.parse(coordPortText),
      );
      coord.writeln(jsonEncode({...eventBase, 'phase': 'ready'}));
      await coord.flush();
      final go = await utf8.decoder
          .bind(coord)
          .transform(const LineSplitter())
          .first;
      if (go != 'go') return;
    } on Object {
      return;
    } finally {
      coord?.destroy();
    }
  }
  final failFixture = Platform.environment['FAKE_CLI_FAIL'];
  if (isBuildOnly) {
    log('end');
    return;
  }
  if (failFixture == fixture) {
    stderr.writeln('forced failure for $fixture');
    log('end');
    exit(1);
  }
  final dir = Directory('${Directory.current.path}/.dart_tool/dartbrew/$verb/ctr/$mode')
    ..createSync(recursive: true);
  const binSha = '51a1f05af85e342e3c849b47d387086476282d5f50dc240c19216d6edfb1eb5a';
  File('${dir.path}/dartbrew-$fixture-$mode.3dsx').writeAsStringSync('bin');
  final runId = fixture.hashCode.abs().toRadixString(16).padLeft(32, '0');
  final isAzahar = args.contains('azahar');
  final identity = {
    'schema': 2,
    'run_id': runId,
    'fixture': fixture,
    'mode': mode,
    'compatibility': 'b' * 64,
    'artifact_sha256': binSha,
    'build_id': 'c' * 64,
    'environment': isAzahar ? 'azahar' : 'hardware',
  };
  final verdictNoCleanup = {
    'outcome': 'pass',
    'reason': null,
    'run_id': runId,
    'artifact_sha256': binSha,
    'sdk_manifest_sha256': Platform.environment['FAKE_MANIFEST']!,
  };
  File('${dir.path}/run.json').writeAsStringSync(jsonEncode(identity));
  File('${dir.path}/verdict.json').writeAsStringSync(jsonEncode({...verdictNoCleanup, 'cleanup': 'pass'}));
  switch (fixture) {
    case 'hello':
      stdout.writeln('hello:42');
    case 'async':
      stdout.writeln('async:pass');
    case 'network_stack':
      stdout.writeln('https:verified workers:2 sum:30');
      stdout.writeln('shelf:ready:17527');
      stdout.writeln('shelf:received');
  }
  stdout.writeln(jsonEncode(verdictNoCleanup));
  log('end');
}
''');
  final cliPath = p.join(
    sdkDir.path,
    Platform.isWindows ? 'dartbrew.exe' : 'dartbrew',
  );
  final result = await Process.run(Platform.resolvedExecutable, [
    'compile',
    'exe',
    source.path,
    '-o',
    cliPath,
  ]);
  expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  return cliPath;
}

typedef _CoordClient = ({Map<String, Object?> ready, Socket socket});

final class _CliCoordinator {
  final ServerSocket _server;
  final _clients = <Socket>[];
  final _iterators = <StreamIterator<String>>[];
  final _waiters = <String, Completer<_CoordClient>>{};
  final _arrived = <String, _CoordClient>{};

  _CliCoordinator._(this._server) {
    _server.listen(_onClient);
  }

  static Future<_CliCoordinator> start() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final coordinator = _CliCoordinator._(server);
    addTearDown(coordinator.close);
    return coordinator;
  }

  int get port => _server.port;

  String _key(String fixture, bool buildOnly) => '$fixture:$buildOnly';

  Future<void> _onClient(Socket socket) async {
    _clients.add(socket);
    socket.done.ignore();
    final iterator = StreamIterator(
      utf8.decoder.bind(socket).transform(const LineSplitter()),
    );
    _iterators.add(iterator);
    try {
      if (!await iterator.moveNext()) return;
      final decoded = jsonDecode(iterator.current) as Map<String, Object?>;
      final key = _key(
        decoded['fixture']! as String,
        decoded['build_only']! as bool,
      );
      final client = (ready: decoded, socket: socket);
      _arrived[key] = client;
      final waiter = _waiters.remove(key);
      if (waiter != null && !waiter.isCompleted) {
        waiter.complete(client);
      }
    } on Object {
      // Child exited before completing handshake.
    }
  }

  void failIfExited(Future<ProcessResult> process) {
    process.then((result) {
      for (final waiter in _waiters.values) {
        if (!waiter.isCompleted) {
          waiter.completeError(
            StateError(
              'qualify_fixtures exited early (${result.exitCode}):\n'
              '${result.stdout}\n${result.stderr}',
            ),
          );
        }
      }
      _waiters.clear();
    });
  }

  Future<_CoordClient> waitFor(String fixture, {required bool buildOnly}) {
    final key = _key(fixture, buildOnly);
    final existing = _arrived[key];
    if (existing != null) return Future.value(existing);
    return _waiters.putIfAbsent(key, Completer<_CoordClient>.new).future;
  }

  Future<void> release(_CoordClient client) async {
    client.socket.writeln('go');
    await client.socket.flush();
  }

  Future<void> close() async {
    await _server.close();
    for (final iterator in _iterators) {
      try {
        await iterator.cancel();
      } on Object {
        // Ignore teardown cancellation errors.
      }
    }
    for (final socket in _clients) {
      socket.destroy();
    }
  }
}

List<Map<String, Object?>> _readEventLogs(Directory logDir) => [
  for (final file in logDir.listSync().whereType<File>())
    for (final line in file.readAsLinesSync())
      if (line.trim().isNotEmpty) jsonDecode(line) as Map<String, Object?>,
];

void main() {
  test(
    'stageStandaloneFixture handles annotations, conditional imports, '
    'exports, comments, raw/triple strings, and rejects escapes/symlinks',
    () {
      final root = _tempDir('qual-stage-');
      final programs = Directory(p.join(root.path, 'programs'))..createSync();
      final standalone = Directory(p.join(root.path, 'standalone'));
      File(p.join(programs.path, 'numeric.dart')).writeAsStringSync(
        "// import 'ignored_comment.dart';\n"
        "/* outer /* inner import 'ignored_nested.dart'; */ still comment */\n"
        "library numeric_fixture;\n"
        "@Deprecated('use something else')\n"
        "import 'numeric/cases.dart';\n"
        "import 'numeric/stub.dart' if (dart.library.io) 'numeric/io.dart';\n"
        "export 'numeric/exported.dart';\n"
        "const raw = r'\\';\n"
        "const multi = '''\n"
        "import 'ignored_string.dart';\n"
        "''';\n"
        'void main() => run();\n',
      );
      File(p.join(programs.path, 'numeric', 'cases.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync("part 'sub.dart';\nvoid run() {}\n");
      File(p.join(programs.path, 'numeric', 'sub.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync("part of numeric_fixture;\n");
      for (final name in ['stub.dart', 'io.dart', 'exported.dart']) {
        File(p.join(programs.path, 'numeric', name))
          ..createSync(recursive: true)
          ..writeAsStringSync('// $name\n');
      }

      final staged = stageStandaloneFixture(
        programsRoot: programs.path,
        standaloneRoot: standalone.path,
        name: 'numeric',
      );
      for (final rel in [
        'numeric.dart',
        'numeric/cases.dart',
        'numeric/sub.dart',
        'numeric/stub.dart',
        'numeric/io.dart',
        'numeric/exported.dart',
      ]) {
        expect(
          File(p.join(staged.path, p.fromUri(rel))).existsSync(),
          isTrue,
          reason: 'Missing staged $rel',
        );
      }

      // Escaping import rejected.
      File(
        p.join(programs.path, 'escape.dart'),
      ).writeAsStringSync("import '../outside.dart';\nvoid main() {}\n");
      expect(
        () => stageStandaloneFixture(
          programsRoot: programs.path,
          standaloneRoot: standalone.path,
          name: 'escape',
        ),
        throwsFormatException,
      );

      // Invalid name rejected.
      expect(
        () => stageStandaloneFixture(
          programsRoot: programs.path,
          standaloneRoot: standalone.path,
          name: '../escape',
        ),
        throwsFormatException,
      );

      // Symlink inside programsRoot rejected (when OS permits links).
      final outside = File(p.join(root.path, 'outside.dart'))
        ..writeAsStringSync('// outside\n');
      try {
        Link(p.join(programs.path, 'linked.dart')).createSync(outside.path);
        File(
          p.join(programs.path, 'sym_entry.dart'),
        ).writeAsStringSync("import 'linked.dart';\nvoid main() {}\n");
        expect(
          () => stageStandaloneFixture(
            programsRoot: programs.path,
            standaloneRoot: standalone.path,
            name: 'sym_entry',
          ),
          throwsFormatException,
        );
      } on FileSystemException {
        // Symlinks may require elevation on Windows.
      }
    },
  );

  test('prepareAzaharWorkerEnv enforces Linux/Windows/macOS isolation rules '
      'and rejects custom storage or portable user/', () {
    final out = _tempDir('qual-env-');
    final exeDir = Directory(p.join(out.path, 'azahar-bin'))..createSync();
    final linuxExe = File(p.join(exeDir.path, 'azahar'))
      ..writeAsStringSync('stub');
    final winExe = File(p.join(exeDir.path, 'azahar.exe'))
      ..writeAsStringSync('stub');

    // Shared DARTBREW_AZAHAR_SDMC override rejected.
    expect(
      () => prepareAzaharWorkerEnv(
        output: out,
        workerIndex: 0,
        jobs: 2,
        azaharOption: linuxExe.path,
        hostEnvironment: {'DARTBREW_AZAHAR_SDMC': '/shared'},
        operatingSystem: 'linux',
      ),
      throwsFormatException,
    );

    // macOS rejected.
    expect(
      () => prepareAzaharWorkerEnv(
        output: out,
        workerIndex: 0,
        jobs: 2,
        azaharOption: linuxExe.path,
        hostEnvironment: {'HOME': out.path},
        operatingSystem: 'macos',
      ),
      throwsFormatException,
    );

    // Missing executable fails closed.
    expect(
      () => prepareAzaharWorkerEnv(
        output: out,
        workerIndex: 0,
        jobs: 2,
        azaharOption: p.join(out.path, 'missing-azahar'),
        hostEnvironment: {'HOME': out.path, 'PATH': ''},
        operatingSystem: 'linux',
      ),
      throwsFormatException,
    );

    // Linux omits XDG_CACHE_HOME so NativeCache remains shared.
    final linuxEnv = prepareAzaharWorkerEnv(
      output: out,
      workerIndex: 0,
      jobs: 2,
      azaharOption: linuxExe.path,
      hostEnvironment: {'HOME': out.path},
      operatingSystem: 'linux',
    );
    expect(linuxEnv['XDG_DATA_HOME'], isNotNull);
    expect(linuxEnv['XDG_CONFIG_HOME'], isNotNull);
    expect(linuxEnv['DARTBREW_AZAHAR_SDMC'], isNotNull);
    expect(linuxEnv.containsKey('XDG_CACHE_HOME'), isFalse);

    // Windows APPDATA isolation and config copy.
    final hostAppData = Directory(p.join(out.path, 'host-appdata'));
    final hostCfgDir = Directory(p.join(hostAppData.path, 'Azahar', 'config'))
      ..createSync(recursive: true);
    File(
      p.join(hostCfgDir.path, 'qt-config.ini'),
    ).writeAsStringSync('[Data%20Storage]\nuse_custom_storage=false\n');
    final winEnv = prepareAzaharWorkerEnv(
      output: out,
      workerIndex: 1,
      jobs: 2,
      azaharOption: winExe.path,
      hostEnvironment: {'APPDATA': hostAppData.path},
      operatingSystem: 'windows',
    );
    expect(winEnv['APPDATA'], isNot(hostAppData.path));
    expect(winEnv['DARTBREW_AZAHAR_SDMC'], isNotNull);
    expect(
      File(
        p.join(winEnv['APPDATA']!, 'Azahar', 'config', 'qt-config.ini'),
      ).existsSync(),
      isTrue,
    );

    // Custom storage enabled in qt-config.ini rejected.
    File(
      p.join(hostCfgDir.path, 'qt-config.ini'),
    ).writeAsStringSync('[Data%20Storage]\nuse_custom_storage=true\n');
    expect(
      () => prepareAzaharWorkerEnv(
        output: out,
        workerIndex: 2,
        jobs: 2,
        azaharOption: winExe.path,
        hostEnvironment: {'APPDATA': hostAppData.path},
        operatingSystem: 'windows',
      ),
      throwsFormatException,
    );

    // Custom storage enabled in emu.ini rejected, including case-insensitive
    // sections/keys and non-false boolean representations.
    File(
      p.join(hostCfgDir.path, 'qt-config.ini'),
    ).writeAsStringSync('[Data%20Storage]\nuse_custom_storage=false\n');
    for (final iniContent in const [
      '[Data Storage]\nuse_custom_storage=true\n',
      '[data storage]\nUSE_CUSTOM_STORAGE=1\n',
      '[data%20storage]\nUse_Custom_Storage=yes\n',
      '[DATA STORAGE]\nuse_custom_storage=True\n',
    ]) {
      File(p.join(hostCfgDir.path, 'emu.ini')).writeAsStringSync(iniContent);
      expect(
        () => prepareAzaharWorkerEnv(
          output: out,
          workerIndex: 3,
          jobs: 2,
          azaharOption: winExe.path,
          hostEnvironment: {'APPDATA': hostAppData.path},
          operatingSystem: 'windows',
        ),
        throwsFormatException,
        reason: iniContent,
      );
    }

    // Portable user/ next to a symlinked executable rejected even when the
    // real target directory has no user/.
    final symDir = Directory(p.join(out.path, 'sym-emu-bin'))..createSync();
    Directory(p.join(symDir.path, 'user')).createSync();
    final symExePath = p.join(
      symDir.path,
      Platform.isWindows ? 'azahar.exe' : 'azahar',
    );
    try {
      Link(
        symExePath,
      ).createSync(Platform.isWindows ? winExe.path : linuxExe.path);
      expect(
        () => prepareAzaharWorkerEnv(
          output: out,
          workerIndex: 5,
          jobs: 2,
          azaharOption: symExePath,
          hostEnvironment: {'HOME': out.path, 'APPDATA': out.path},
          operatingSystem: Platform.isWindows ? 'windows' : 'linux',
        ),
        throwsFormatException,
      );
    } on FileSystemException {
      // Symlinks may require elevation on Windows.
    }

    // Portable user/ next to executable rejected on both Linux and Windows.
    Directory(p.join(exeDir.path, 'user')).createSync();
    for (final (os, exe) in [('linux', linuxExe), ('windows', winExe)]) {
      expect(
        () => prepareAzaharWorkerEnv(
          output: out,
          workerIndex: 4,
          jobs: 2,
          azaharOption: exe.path,
          hostEnvironment: {'HOME': out.path, 'APPDATA': out.path},
          operatingSystem: os,
        ),
        throwsFormatException,
      );
    }
  });

  test('qualify_fixtures validates --jobs constraints loudly', () async {
    final temp = _tempDir('qual-args-');
    final sdkDir = Directory(p.join(temp.path, 'sdk'))..createSync();
    await _compileFakeCli(sdkDir);
    File(p.join(sdkDir.path, 'sdk.json')).writeAsStringSync('{}');

    for (final extra in [
      ['-d', '192.168.1.50', '--jobs', '2'],
      ['-d', 'azahar', '--host-port', '17499', '--jobs', '2'],
    ]) {
      final res = await Process.run(Platform.resolvedExecutable, [
        'bin/qualify_fixtures.dart',
        '--sdk',
        sdkDir.path,
        '--output',
        p.join(temp.path, 'out-${extra.hashCode}'),
        '--only',
        'hello',
        ...extra,
      ]);
      expect(res.exitCode, 64, reason: '${res.stderr}');
    }
  });

  test(
    'qualify_fixtures --jobs 2 runs non-network fixtures in parallel with '
    'isolated sdmc/ports, records hooks_sqlite n/a, and serializes '
    'network_stack',
    skip: Platform.isMacOS
        ? 'macOS Azahar does not support per-worker user directory isolation'
        : false,
    () async {
      final temp = _tempDir('qual-par-');
      final sdkDir = Directory(p.join(temp.path, 'sdk'))..createSync();
      await _compileFakeCli(sdkDir);
      File(p.join(sdkDir.path, 'sdk.json')).writeAsStringSync('{}');
      final azaharExe = _fakeAzaharExe(temp);
      final logDir = Directory(p.join(temp.path, 'events'))..createSync();
      final outDir = p.join(temp.path, 'out');
      final fakeHost = Directory(p.join(temp.path, 'fake-host'))..createSync();
      final coordinator = await _CliCoordinator.start();
      final procFuture = Process.run(
        Platform.resolvedExecutable,
        [
          'bin/qualify_fixtures.dart',
          '--sdk',
          sdkDir.path,
          '--azahar',
          azaharExe.path,
          '--output',
          outDir,
          '--jobs',
          '2',
          '--external-peer',
          '--only',
          'hello',
          '--only',
          'async',
          '--only',
          'hooks_sqlite',
          '--only',
          'network_stack',
        ],
        environment: {
          'APPDATA': fakeHost.path,
          'HOME': fakeHost.path,
          'XDG_DATA_HOME': fakeHost.path,
          'DARTBREW_AZAHAR_SDMC': '',
          'FAKE_CLI_LOG_DIR': logDir.path,
          'FAKE_MANIFEST': _emptyObjSha,
          'FAKE_CLI_COORD_PORT': '${coordinator.port}',
        },
      );
      coordinator.failIfExited(procFuture);
      final [hello, asyncFixture] = await Future.wait([
        coordinator.waitFor('hello', buildOnly: false),
        coordinator.waitFor('async', buildOnly: false),
      ]);
      expect(hello.ready['sdmc'], isNot(asyncFixture.ready['sdmc']));
      expect(hello.ready['port'], isNot(asyncFixture.ready['port']));
      await coordinator.release(hello);
      await coordinator.release(asyncFixture);
      final net = await coordinator.waitFor('network_stack', buildOnly: false);
      await coordinator.release(net);

      final res = await procFuture;
      expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
      final fixturesJson =
          jsonDecode(File(p.join(outDir, 'fixtures.json')).readAsStringSync())
              as Map<String, Object?>;
      final rows = fixturesJson['fixtures']! as Map<String, Object?>;
      expect((rows['hello']! as Map<String, Object?>)['result'], 'pass');
      expect((rows['async']! as Map<String, Object?>)['result'], 'pass');
      expect(
        (rows['hooks_sqlite']! as Map<String, Object?>)['result'],
        'not_applicable',
      );
      expect(
        (rows['network_stack']! as Map<String, Object?>)['result'],
        'pass',
      );

      final events = _readEventLogs(logDir);
      final starts = {
        for (final e in events)
          if (e['phase'] == 'start') e['fixture'] as String: e,
      };
      final ends = {
        for (final e in events)
          if (e['phase'] == 'end') e['fixture'] as String: e,
      };
      expect(starts.keys, containsAll(['hello', 'async', 'network_stack']));
      expect(ends.keys, containsAll(['hello', 'async', 'network_stack']));
      expect(starts['hello']!['sdmc'], isNot(starts['async']!['sdmc']));
      expect(starts['hello']!['port'], isNot(starts['async']!['port']));
      final netStart = starts['network_stack']!['ts'] as int;
      expect(netStart, greaterThanOrEqualTo(ends['hello']!['ts'] as int));
      expect(netStart, greaterThanOrEqualTo(ends['async']!['ts'] as int));
    },
  );

  test(
    'qualify_fixtures --jobs 2 isolates a failing fixture from siblings and '
    'network_stack',
    skip: Platform.isMacOS
        ? 'macOS Azahar does not support per-worker user directory isolation'
        : false,
    () async {
      final temp = _tempDir('qual-par-fail-');
      final sdkDir = Directory(p.join(temp.path, 'sdk'))..createSync();
      await _compileFakeCli(sdkDir);
      File(p.join(sdkDir.path, 'sdk.json')).writeAsStringSync('{}');
      final azaharExe = _fakeAzaharExe(temp);
      final logDir = Directory(p.join(temp.path, 'events'))..createSync();
      final outDir = p.join(temp.path, 'out');
      final fakeHost = Directory(p.join(temp.path, 'fake-host'))..createSync();
      final coordinator = await _CliCoordinator.start();

      final procFuture = Process.run(
        Platform.resolvedExecutable,
        [
          'bin/qualify_fixtures.dart',
          '--sdk',
          sdkDir.path,
          '--azahar',
          azaharExe.path,
          '--output',
          outDir,
          '--jobs',
          '2',
          '--external-peer',
          '--only',
          'hello',
          '--only',
          'async',
          '--only',
          'network_stack',
        ],
        environment: {
          'APPDATA': fakeHost.path,
          'HOME': fakeHost.path,
          'XDG_DATA_HOME': fakeHost.path,
          'DARTBREW_AZAHAR_SDMC': '',
          'FAKE_CLI_LOG_DIR': logDir.path,
          'FAKE_MANIFEST': _emptyObjSha,
          'FAKE_CLI_FAIL': 'hello',
          'FAKE_CLI_COORD_PORT': '${coordinator.port}',
        },
      );
      coordinator.failIfExited(procFuture);
      final [hello, asyncFixture] = await Future.wait([
        coordinator.waitFor('hello', buildOnly: false),
        coordinator.waitFor('async', buildOnly: false),
      ]);
      await coordinator.release(hello);
      await coordinator.release(asyncFixture);
      final net = await coordinator.waitFor('network_stack', buildOnly: false);
      await coordinator.release(net);

      final res = await procFuture;
      expect(res.exitCode, 1);
      final fixturesJson =
          jsonDecode(File(p.join(outDir, 'fixtures.json')).readAsStringSync())
              as Map<String, Object?>;
      final rows = fixturesJson['fixtures']! as Map<String, Object?>;
      expect((rows['hello']! as Map<String, Object?>)['result'], 'fail');
      expect((rows['async']! as Map<String, Object?>)['result'], 'pass');
      expect(
        (rows['network_stack']! as Map<String, Object?>)['result'],
        'pass',
      );
    },
  );

  test(
    'console qualification pipelines --build-only 1-ahead and kills prebuild on '
    'hardware failure',
    () async {
      final temp = _tempDir('qual-pipe-');
      final sdkDir = Directory(p.join(temp.path, 'sdk'))..createSync();
      await _compileFakeCli(sdkDir);
      File(p.join(sdkDir.path, 'sdk.json')).writeAsStringSync('{}');
      final logDir = Directory(p.join(temp.path, 'events'))..createSync();
      final coordinator = await _CliCoordinator.start();

      final procFuture = Process.run(
        Platform.resolvedExecutable,
        [
          'bin/qualify_fixtures.dart',
          '--sdk',
          sdkDir.path,
          '--output',
          p.join(temp.path, 'out'),
          '-d',
          '127.0.0.1',
          '--mode',
          'jit',
          '--only',
          'hello',
          '--only',
          'async',
        ],
        environment: {
          'FAKE_CLI_LOG_DIR': logDir.path,
          'FAKE_MANIFEST': _emptyObjSha,
          'FAKE_CLI_FAIL': 'hello',
          'FAKE_CLI_COORD_PORT': '${coordinator.port}',
        },
      );
      coordinator.failIfExited(procFuture);
      final [hello, _] = await Future.wait([
        coordinator.waitFor('hello', buildOnly: false),
        coordinator.waitFor('async', buildOnly: true),
      ]);
      // Release only hello; leave async --build-only blocked so failure kills it.
      await coordinator.release(hello);

      final res = await procFuture;
      expect(res.exitCode, 1);
      final events = _readEventLogs(logDir);
      expect(
        events.any(
          (e) =>
              e['fixture'] == 'async' &&
              e['build_only'] == true &&
              e['phase'] == 'start',
        ),
        isTrue,
      );
      expect(
        events.any(
          (e) =>
              e['fixture'] == 'async' &&
              e['build_only'] == true &&
              e['phase'] == 'end',
        ),
        isFalse,
      );
      expect(
        events.any((e) => e['fixture'] == 'async' && e['build_only'] == false),
        isFalse,
      );
    },
  );
}

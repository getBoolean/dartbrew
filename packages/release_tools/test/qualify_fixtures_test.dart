import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/qualify_runner.dart';
import 'package:test/test.dart';

import 'support/test_folder.dart';

const _emptyObjSha =
    '44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a';

Directory _tempDir(String prefix) => testFolder(prefix);

void _createDirectoryLink(String linkPath, String targetPath) {
  if (Platform.isWindows) {
    final result = Process.runSync('cmd', [
      '/c',
      'mklink',
      '/J',
      linkPath.replaceAll('/', Platform.pathSeparator),
      targetPath.replaceAll('/', Platform.pathSeparator),
    ]);
    if (result.exitCode != 0) {
      throw ProcessException('cmd', ['mklink', '/J'], '${result.stderr}');
    }
  } else {
    Link(linkPath).createSync(targetPath);
  }
  addTearDown(() {
    if (FileSystemEntity.typeSync(linkPath, followLinks: false) ==
        FileSystemEntityType.link) {
      Link(linkPath).deleteSync();
    }
  });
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
    if (Platform.environment['FAKE_CLI_FAIL_PREBUILD'] == fixture) {
      stderr.writeln('forced prebuild failure for $fixture');
      log('end');
      exit(1);
    }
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
  final runId = Platform.environment['FAKE_CLI_RUN_ID'] ??
      fixture.hashCode.abs().toRadixString(16).padLeft(32, '0');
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

typedef _CoordClient = ({
  Map<String, Object?> ready,
  Socket socket,
  Future<void> disconnected,
});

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
      final disconnected = iterator.moveNext().then<void>(
        (_) {},
        onError: (Object _) {},
      );
      final client = (
        ready: decoded,
        socket: socket,
        disconnected: disconnected,
      );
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

      // Symlink inside programsRoot rejected (when OS permits file symlinks).
      final outside = File(p.join(root.path, 'outside.dart'))
        ..writeAsStringSync('// outside\n');
      final linkedDartPath = p.join(programs.path, 'linked.dart');
      var dartLinkCreated = false;
      try {
        Link(linkedDartPath).createSync(outside.path);
        dartLinkCreated = true;
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        // File symlinks may require elevation on Windows.
      }
      if (dartLinkCreated) {
        addTearDown(() {
          if (FileSystemEntity.typeSync(linkedDartPath, followLinks: false) ==
              FileSystemEntityType.link) {
            Link(linkedDartPath).deleteSync();
          }
        });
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
    var exeLinkCreated = false;
    try {
      Link(
        symExePath,
      ).createSync(Platform.isWindows ? winExe.path : linuxExe.path);
      exeLinkCreated = true;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
      // File symlinks may require elevation on Windows.
    }
    if (exeLinkCreated) {
      addTearDown(() {
        if (FileSystemEntity.typeSync(symExePath, followLinks: false) ==
            FileSystemEntityType.link) {
          Link(symExePath).deleteSync();
        }
      });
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

  test(
    'prebuildSpecFor skips unsupported fixtures and uses test verb for snake '
    'and dartbrew_test',
    () {
      for (final skipped in const [
        'created_project_test',
        'kernel_uri',
        'ffigen_libctru',
        'package_entry',
      ]) {
        expect(
          prebuildSpecFor(
            name: skipped,
            work: 'work',
            programs: 'programs',
            standalone: false,
            azahar: false,
          ),
          isNull,
          reason: skipped,
        );
      }
      final snake = prebuildSpecFor(
        name: 'snake',
        work: 'work',
        programs: 'programs',
        standalone: false,
        azahar: false,
      )!;
      expect(snake.verb, 'test');
      expect(snake.trailingArgs, ['test/paired_io.dart']);

      final dbTest = prebuildSpecFor(
        name: 'dartbrew_test',
        work: 'work',
        programs: 'programs',
        standalone: false,
        azahar: false,
      )!;
      expect(dbTest.verb, 'test');
      expect(dbTest.trailingArgs, isEmpty);

      final standalone = prebuildSpecFor(
        name: 'hello',
        work: 'work',
        programs: 'programs',
        standalone: true,
        azahar: false,
      )!;
      expect(standalone.verb, 'run');
      expect(standalone.trailingArgs, ['hello.dart']);
    },
  );

  test('console qualification pipelining completes happy path and survives a '
      'failing prebuild', () async {
    final temp = _tempDir('qual-pipe-ok-');
    final sdkDir = Directory(p.join(temp.path, 'sdk'))..createSync();
    await _compileFakeCli(sdkDir);
    File(p.join(sdkDir.path, 'sdk.json')).writeAsStringSync('{}');
    final logDir = Directory(p.join(temp.path, 'events'))..createSync();
    final outDir = p.join(temp.path, 'out');
    final coordinator = await _CliCoordinator.start();

    final procFuture = Process.run(
      Platform.resolvedExecutable,
      [
        'bin/qualify_fixtures.dart',
        '--sdk',
        sdkDir.path,
        '--output',
        outDir,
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
        'FAKE_CLI_FAIL_PREBUILD': 'async',
        'FAKE_CLI_COORD_PORT': '${coordinator.port}',
      },
    );
    coordinator.failIfExited(procFuture);
    final [hello, asyncPrebuild] = await Future.wait([
      coordinator.waitFor('hello', buildOnly: false),
      coordinator.waitFor('async', buildOnly: true),
    ]);
    await coordinator.release(asyncPrebuild);
    await coordinator.release(hello);
    final asyncRun = await coordinator.waitFor('async', buildOnly: false);
    await coordinator.release(asyncRun);

    final res = await procFuture;
    expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
    final fixturesJson =
        jsonDecode(File(p.join(outDir, 'fixtures.json')).readAsStringSync())
            as Map<String, Object?>;
    final rows = fixturesJson['fixtures']! as Map<String, Object?>;
    expect((rows['hello']! as Map<String, Object?>)['result'], 'pass');
    expect((rows['async']! as Map<String, Object?>)['result'], 'pass');
  });

  test('stageStandaloneFixture rejects non-file/query/fragment/encoded escapes '
      'and stages URI part-of and cyclic imports', () {
    final root = _tempDir('qual-stage-edge-');
    final programs = Directory(p.join(root.path, 'programs'))..createSync();
    final standalone = Directory(p.join(root.path, 'standalone'));

    for (final (name, directive) in [
      ('bad_file_uri', "import 'file:///etc/passwd';"),
      ('bad_query', "import 'sub.dart?x=1';"),
      ('bad_fragment', "import 'sub.dart#frag';"),
      ('bad_encoded', "import '%2e%2e/outside.dart';"),
    ]) {
      File(
        p.join(programs.path, '$name.dart'),
      ).writeAsStringSync('$directive\nvoid main() {}\n');
      expect(
        () => stageStandaloneFixture(
          programsRoot: programs.path,
          standaloneRoot: standalone.path,
          name: name,
        ),
        throwsFormatException,
        reason: name,
      );
    }

    File(p.join(programs.path, 'cycle.dart')).writeAsStringSync(
      "import 'cycle/a.dart';\npart 'cycle/p.dart';\nvoid main() {}\n",
    );
    File(p.join(programs.path, 'cycle', 'a.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync("import 'b.dart';\n");
    File(p.join(programs.path, 'cycle', 'b.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync("import 'a.dart';\nimport '../cycle.dart';\n");
    File(p.join(programs.path, 'cycle', 'p.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync("part of '../cycle.dart';\n");

    final staged = stageStandaloneFixture(
      programsRoot: programs.path,
      standaloneRoot: standalone.path,
      name: 'cycle',
    );
    for (final rel in [
      'cycle.dart',
      'cycle/a.dart',
      'cycle/b.dart',
      'cycle/p.dart',
    ]) {
      expect(
        File(p.join(staged.path, p.fromUri(rel))).existsSync(),
        isTrue,
        reason: rel,
      );
    }
  });

  test(
    'writeFileAtomic refuses junctioned/symlinked parent and directory targets',
    () {
      final root = _tempDir('qual-atomic-');
      final realDir = Directory(p.join(root.path, 'real'))..createSync();
      final targetFile = p.join(realDir.path, 'data.json');
      writeFileAtomic(targetFile, '{"ok":true}');
      expect(File(targetFile).readAsStringSync(), '{"ok":true}');

      final linkDirPath = p.join(root.path, 'linked_parent');
      _createDirectoryLink(linkDirPath, realDir.path);
      expect(
        () => writeFileAtomic(p.join(linkDirPath, 'data.json'), 'nope'),
        throwsA(isA<FileSystemException>()),
      );

      final subDir = Directory(p.join(realDir.path, 'subdir'))..createSync();
      expect(
        () => writeFileAtomic(subDir.path, 'nope'),
        throwsA(isA<FileSystemException>()),
      );
    },
  );

  test('writeFileAtomic refuses symbolic link file targets', () {
    final root = _tempDir('qual-atomic-filelink-');
    final realFile = File(p.join(root.path, 'real.txt'))
      ..writeAsStringSync('keep');
    final linkPath = p.join(root.path, 'link.txt');
    try {
      Link(linkPath).createSync(realFile.path);
    } on FileSystemException catch (error) {
      if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
      markTestSkipped('Host does not permit creating symbolic links.');
      return;
    }
    addTearDown(() {
      if (FileSystemEntity.typeSync(linkPath, followLinks: false) ==
          FileSystemEntityType.link) {
        Link(linkPath).deleteSync();
      }
    });
    expect(
      () => writeFileAtomic(linkPath, 'overwrite'),
      throwsA(isA<FileSystemException>()),
    );
    expect(realFile.readAsStringSync(), 'keep');
  });

  test(
    'prepareAzaharWorkerEnv checks Linux XDG_DATA_HOME/HOME custom storage and '
    'discovers Azahar via DARTBREW_AZAHAR and PATH',
    () {
      final out = _tempDir('qual-env-linux-');
      final binDir = Directory(p.join(out.path, 'bin'))..createSync();
      final linuxExe = File(p.join(binDir.path, 'azahar'))
        ..writeAsStringSync('stub');

      final viaEnv = prepareAzaharWorkerEnv(
        output: out,
        workerIndex: 0,
        jobs: 2,
        azaharOption: null,
        hostEnvironment: {'HOME': out.path, 'DARTBREW_AZAHAR': linuxExe.path},
        operatingSystem: 'linux',
      );
      expect(viaEnv['XDG_DATA_HOME'], isNotNull);

      final viaPath = prepareAzaharWorkerEnv(
        output: out,
        workerIndex: 1,
        jobs: 2,
        azaharOption: null,
        hostEnvironment: {'HOME': out.path, 'PATH': binDir.path},
        operatingSystem: 'linux',
      );
      expect(viaPath['XDG_DATA_HOME'], isNotNull);

      final xdgRoot = Directory(p.join(out.path, 'xdg-data'));
      final xdgConfig = Directory(p.join(xdgRoot.path, 'azahar-emu', 'config'))
        ..createSync(recursive: true);
      File(
        p.join(xdgConfig.path, 'qt-config.ini'),
      ).writeAsStringSync('[Data%20Storage]\nuse_custom_storage=true\n');
      expect(
        () => prepareAzaharWorkerEnv(
          output: out,
          workerIndex: 2,
          jobs: 2,
          azaharOption: linuxExe.path,
          hostEnvironment: {'XDG_DATA_HOME': xdgRoot.path},
          operatingSystem: 'linux',
        ),
        throwsFormatException,
      );

      final homeRoot = Directory(p.join(out.path, 'fake-home'));
      final homeConfig = Directory(
        p.join(homeRoot.path, '.local', 'share', 'azahar-emu', 'config'),
      )..createSync(recursive: true);
      File(
        p.join(homeConfig.path, 'emu.ini'),
      ).writeAsStringSync('[Data Storage]\nuse_custom_storage=true\n');
      expect(
        () => prepareAzaharWorkerEnv(
          output: out,
          workerIndex: 3,
          jobs: 2,
          azaharOption: linuxExe.path,
          hostEnvironment: {'HOME': homeRoot.path},
          operatingSystem: 'linux',
        ),
        throwsFormatException,
      );
    },
  );

  test('qualify_fixtures rejects duplicate run_id and refuses output inside '
      'fixture sources', () async {
    final temp = _tempDir('qual-guards-');
    final sdkDir = Directory(p.join(temp.path, 'sdk'))..createSync();
    await _compileFakeCli(sdkDir);
    File(p.join(sdkDir.path, 'sdk.json')).writeAsStringSync('{}');
    final logDir = Directory(p.join(temp.path, 'events'))..createSync();

    // Output inside fixture sources refused before creating directory.
    final repoRoot = p.normalize(p.join(Directory.current.path, '..', '..'));
    final insideSources = p.join(
      repoRoot,
      'test',
      'programs',
      '__qualify_refused_output__',
    );
    final insideRes = await Process.run(Platform.resolvedExecutable, [
      'bin/qualify_fixtures.dart',
      '--sdk',
      sdkDir.path,
      '--output',
      insideSources,
      '-d',
      '127.0.0.1',
      '--mode',
      'jit',
      '--only',
      'hello',
    ]);
    expect(insideRes.exitCode, 64);
    expect(insideRes.stderr, contains('Output inside fixture sources'));
    expect(Directory(insideSources).existsSync(), isFalse);

    // Duplicate run_id across fixtures fails the run.
    final dupOut = p.join(temp.path, 'dup-out');
    final dupRes = await Process.run(
      Platform.resolvedExecutable,
      [
        'bin/qualify_fixtures.dart',
        '--sdk',
        sdkDir.path,
        '--output',
        dupOut,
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
        'FAKE_CLI_RUN_ID': 'a' * 32,
      },
    );
    expect(dupRes.exitCode, 1);
    expect(dupRes.stderr, contains('Reused run ID'));
  });

  test(
    'qualify_fixtures tears down peer.py when network_stack fails',
    () async {
      final temp = _tempDir('qual-peer-');
      final sdkDir = Directory(p.join(temp.path, 'sdk'))..createSync();
      final logDir = Directory(p.join(temp.path, 'logs'))..createSync();
      await _compileFakeCli(sdkDir);
      File(p.join(sdkDir.path, 'sdk.json')).writeAsStringSync('{}');

      final pythonProbe = Process.runSync(
        Platform.isWindows ? 'py' : 'python3',
        [if (Platform.isWindows) '-3', '--version'],
      );
      if (pythonProbe.exitCode != 0) {
        markTestSkipped('Python 3 launcher unavailable on this host.');
        return;
      }

      ServerSocket peerListener;
      try {
        peerListener = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          17527,
        );
      } on SocketException {
        markTestSkipped('Loopback port 17527 is already in use on this host.');
        return;
      }
      addTearDown(peerListener.close);

      final peerConnected = Completer<Socket?>();
      final peerSub = peerListener.listen((socket) {
        if (!peerConnected.isCompleted) {
          peerConnected.complete(socket);
        } else {
          socket.destroy();
        }
      });
      addTearDown(peerSub.cancel);

      final coordinator = await _CliCoordinator.start();
      final peerOut = p.join(temp.path, 'peer-out');
      final procFuture = Process.run(
        Platform.resolvedExecutable,
        [
          'bin/qualify_fixtures.dart',
          '--sdk',
          sdkDir.path,
          '--output',
          peerOut,
          '-d',
          '127.0.0.1',
          '--mode',
          'jit',
          '--only',
          'network_stack',
        ],
        environment: {
          'FAKE_CLI_LOG_DIR': logDir.path,
          'FAKE_MANIFEST': _emptyObjSha,
          'FAKE_CLI_FAIL': 'network_stack',
          'FAKE_CLI_COORD_PORT': '${coordinator.port}',
        },
      );
      coordinator.failIfExited(procFuture);
      final net = await coordinator.waitFor('network_stack', buildOnly: false);
      final peerSocket = await Future.any<Socket?>([
        peerConnected.future,
        procFuture.then((_) => null),
      ]).timeout(const Duration(seconds: 10));
      if (peerSocket != null) {
        addTearDown(peerSocket.destroy);
      }
      await coordinator.release(net);
      final peerRes = await procFuture;
      expect(peerRes.exitCode, 1);
      expect(peerSocket, isNotNull);
      await peerSocket!.drain<void>().catchError((Object _) {});
    },
  );
}

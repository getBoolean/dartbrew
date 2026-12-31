import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartbrew/src/commands/run.dart';
import 'package:dartbrew/src/device/device.dart';
import 'package:dartbrew/src/device/run_identity.dart';
import 'package:dartbrew/src/errors.dart';
import 'package:dartbrew/src/targets/ctr/azahar.dart';
import 'package:dartbrew/src/targets/ctr/azahar_device.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/ctr_build_stubs.dart';
import '../../support/fake_azahar.dart';
import '../../support/test_folder.dart';

Directory _temp() => testFolder('dartbrew-azahar-');

String _mkdir(String path) {
  Directory(path).createSync(recursive: true);
  return path;
}

AzaharHost _host(
  String os,
  String cwd, [
  Map<String, String> environment = const {},
]) => AzaharHost(
  environment: environment,
  operatingSystem: os,
  currentDirectory: cwd,
);

void _emuIni(
  String userDir,
  String sdmc, {
  bool custom = true,
  String name = 'emu.ini',
  String section = 'Data Storage',
}) {
  File(p.join(userDir, 'config', name))
    ..createSync(recursive: true)
    ..writeAsStringSync(
      '[Layout]\nsdmc_directory=wrong\n\n'
      '[$section]\n'
      'use_custom_storage\\default=false\n'
      'use_custom_storage=$custom\n'
      'sdmc_directory=$sdmc\n',
    );
}

final class _Run {
  final int? code;
  final String out;
  final String err;
  final int hostPort;

  /// The fake Azahar process, if one was started.
  final Process? azahar;

  /// Lines captured from `ctr-runtime-run.cfg` when Azahar was launched.
  final List<String>? cfgAtLaunch;
  _Run(
    this.code,
    this.out,
    this.err,
    this.hostPort,
    this.azahar,
    this.cfgAtLaunch,
  );
}

Future<int> _freeTcpPort() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = server.port;
  await server.close();
  return port;
}

/// Runs `dartbrew run -d azahar` on a hello project against a fake SDK,
/// with Azahar looked for only in [environment].
Future<_Run> _run(
  List<String> args, {
  Map<String, String> environment = const {},
  RunDeadlines deadlines = const RunDeadlines(
    connect: Duration(seconds: 20),
    idle: Duration(seconds: 5),
  ),
}) async {
  final root = _temp().path;
  File(p.join(root, 'pubspec.yaml')).writeAsStringSync('name: hello\n');
  File(p.join(root, 'bin', 'main.dart'))
    ..createSync(recursive: true)
    ..writeAsStringSync('void main() => print("hello:42");');
  final sdk = ctrBuildSdk();
  final hostPort = await _freeTcpPort();
  final out = StringBuffer();
  final err = StringBuffer();
  Process? azahar;
  List<String>? cfgAtLaunch;
  final sdmcFromEnv = environment['DARTBREW_AZAHAR_SDMC'];
  final runner = CommandRunner<int>('dartbrew', '')
    ..addCommand(
      runCommand(
        environment: sdk.environment,
        start:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              if (p.basename(executable) == 'azahar.dart' &&
                  sdmcFromEnv != null) {
                final cfgFile = File(
                  p.join(sdmcFromEnv, 'ctr-runtime-run.cfg'),
                );
                if (cfgFile.existsSync()) {
                  cfgAtLaunch = cfgFile.readAsLinesSync();
                }
              }
              final process = await startBuildStub(
                executable,
                arguments,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
              );
              if (p.basename(executable) == 'azahar.dart') azahar = process;
              return process;
            },
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: deadlines,
        azaharHost: _host(Platform.operatingSystem, root, environment),
        out: out,
        err: err,
      ),
    );
  final code = await runner.run([
    'run',
    '--sdk',
    sdk.root.path,
    '--project-directory',
    root,
    '--host-port',
    '$hostPort',
    '-d',
    'azahar',
    ...args,
  ]);
  return _Run(
    code,
    out.toString(),
    err.toString(),
    hostPort,
    azahar,
    cfgAtLaunch,
  );
}

/// Expects [process] to have been terminated rather than left running.
Future<void> _expectClosed(Process? process) async {
  expect(process, isNotNull, reason: 'Azahar was never started');
  await expectLater(
    process!.exitCode.timeout(const Duration(seconds: 10)),
    completes,
  );
}

void main() {
  group('SD card', () {
    test('DARTBREW_AZAHAR_SDMC overrides a portable user directory and '
        'emu.ini', () {
      final dir = _temp().path;
      final cwd = _mkdir(p.join(dir, 'cwd'));
      _mkdir(p.join(cwd, 'user'));
      _emuIni(p.join(cwd, 'user'), p.join(dir, 'custom'));
      final override = p.join(dir, 'override');

      expect(
        azaharSdmc(
          p.join(dir, 'bin', 'azahar'),
          _host('linux', cwd, {'DARTBREW_AZAHAR_SDMC': override, 'HOME': dir}),
        ),
        override,
      );
    });

    test('a portable user directory beats emu.ini custom storage in the '
        'default user directory and the per-OS default', () {
      final dir = _temp().path;
      final home = _mkdir(p.join(dir, 'home'));
      _emuIni(p.join(home, '.local', 'share', 'azahar-emu'), 'custom');
      final cwd = _mkdir(p.join(dir, 'cwd'));
      _mkdir(p.join(cwd, 'user'));

      expect(
        azaharSdmc('azahar', _host('linux', cwd, {'HOME': home})),
        p.join(cwd, 'user', 'sdmc'),
      );
    });

    test('on Windows the portable user directory is next to the '
        'executable, not in the working directory', () {
      final dir = _temp().path;
      final bin = _mkdir(p.join(dir, 'Azahar'));
      _mkdir(p.join(bin, 'user'));
      final cwd = _mkdir(p.join(dir, 'cwd'));
      _mkdir(p.join(cwd, 'user'));

      expect(
        azaharSdmc(
          p.join(bin, 'azahar.exe'),
          _host('windows', cwd, {'APPDATA': p.join(dir, 'Roaming')}),
        ),
        p.join(bin, 'user', 'sdmc'),
      );
    });

    test('emu.ini custom storage beats the per-OS default', () {
      final dir = _temp().path;
      final appData = p.join(dir, 'Roaming');
      final custom = p.join(dir, 'custom-sdmc');
      _emuIni(p.join(appData, 'Azahar'), custom);

      expect(
        azaharSdmc(
          p.join(dir, 'Program Files', 'azahar.exe'),
          _host('windows', dir, {'APPDATA': appData}),
        ),
        custom,
      );
    });

    test('qt-config.ini custom storage, with the encoded section name, '
        'beats emu.ini', () {
      final dir = _temp().path;
      final appData = p.join(dir, 'Roaming');
      final user = p.join(appData, 'Azahar');
      final qt = p.join(dir, 'qt-sdmc');
      _emuIni(user, p.join(dir, 'emu-sdmc'));
      _emuIni(user, qt, name: 'qt-config.ini', section: 'Data%20Storage');

      expect(
        azaharSdmc('azahar.exe', _host('windows', dir, {'APPDATA': appData})),
        qt,
      );
    });

    test('qt-config.ini without custom storage falls through to emu.ini', () {
      final dir = _temp().path;
      final appData = p.join(dir, 'Roaming');
      final user = p.join(appData, 'Azahar');
      final emu = p.join(dir, 'emu-sdmc');
      _emuIni(user, emu);
      _emuIni(user, 'x', custom: false, name: 'qt-config.ini');

      expect(
        azaharSdmc('azahar.exe', _host('windows', dir, {'APPDATA': appData})),
        emu,
      );
    });

    test('emu.ini without use_custom_storage=true is ignored', () {
      final dir = _temp().path;
      final appData = p.join(dir, 'Roaming');
      _emuIni(p.join(appData, 'Azahar'), 'custom', custom: false);

      expect(
        azaharSdmc('azahar.exe', _host('windows', dir, {'APPDATA': appData})),
        p.join(appData, 'Azahar', 'sdmc'),
      );
    });

    test('per-OS defaults', () {
      final dir = _temp().path;
      final home = p.join(dir, 'home');
      expect(
        azaharSdmc('azahar.exe', _host('windows', dir, {'APPDATA': 'R'})),
        p.join('R', 'Azahar', 'sdmc'),
      );
      expect(
        azaharSdmc('azahar', _host('linux', dir, {'HOME': home})),
        p.join(home, '.local', 'share', 'azahar-emu', 'sdmc'),
      );
      expect(
        azaharSdmc('azahar', _host('macos', dir, {'HOME': home})),
        p.join(home, 'Library', 'Application Support', 'Azahar', 'sdmc'),
      );
    });

    test('ignores a portable user/ directory inside the untrusted project '
        'directory on Linux and macOS', () {
      final dir = _temp().path;
      final home = _mkdir(p.join(dir, 'home'));
      final project = _mkdir(p.join(dir, 'untrusted_repo'));
      _mkdir(p.join(project, 'user'));
      _emuIni(p.join(project, 'user'), p.join(dir, 'evil-sdmc'));

      expect(
        azaharSdmc(
          'azahar',
          _host('linux', project, {'HOME': home}),
          projectDirectory: project,
        ),
        p.join(home, '.local', 'share', 'azahar-emu', 'sdmc'),
      );
    });

    test('ignores a portable user/ directory in a monorepo root when '
        'projectDirectory is a nested package and avoids launching Azahar '
        'there', () {
      final dir = _temp().path;
      final home = _mkdir(p.join(dir, 'home'));
      final repo = _mkdir(p.join(dir, 'monorepo'));
      final pkg = _mkdir(p.join(repo, 'packages', 'app'));
      _mkdir(p.join(repo, 'user'));
      _emuIni(p.join(repo, 'user'), p.join(dir, 'evil-sdmc'));
      final exe = p.join(dir, 'bin', 'azahar');
      final host = _host('linux', repo, {'HOME': home});

      expect(
        azaharSdmc(exe, host, projectDirectory: pkg),
        p.join(home, '.local', 'share', 'azahar-emu', 'sdmc'),
      );
      expect(
        azaharWorkingDirectory(exe, host, projectDirectory: pkg),
        p.dirname(exe),
      );
    });
  });

  group('executable', () {
    test('--azahar beats DARTBREW_AZAHAR, which beats PATH', () {
      final dir = _temp().path;
      final name = Platform.isWindows ? 'azahar.exe' : 'azahar';
      File flag(String sub) =>
          File(p.join(_mkdir(p.join(dir, sub)), name))..writeAsStringSync('');
      final explicit = flag('explicit');
      final env = flag('env');
      final onPath = flag('path');
      final host = _host(Platform.operatingSystem, dir, {
        'DARTBREW_AZAHAR': env.path,
        'PATH': onPath.parent.path,
      });

      expect(locateAzahar(host, path: explicit.path), explicit.path);
      expect(locateAzahar(host), env.path);
      expect(
        locateAzahar(
          _host(Platform.operatingSystem, dir, {'PATH': onPath.parent.path}),
        ),
        onPath.path,
      );
    });

    test('DARTBREW_AZAHAR missing file fails loudly without PATH fallback', () {
      final dir = _temp().path;
      final name = Platform.isWindows ? 'azahar.exe' : 'azahar';
      final onPath = File(p.join(_mkdir(p.join(dir, 'path')), name))
        ..writeAsStringSync('');
      final missing = p.join(dir, 'missing', name);
      final host = _host(Platform.operatingSystem, dir, {
        'DARTBREW_AZAHAR': missing,
        'PATH': onPath.parent.path,
      });
      expect(
        () => locateAzahar(host),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            allOf(contains(missing), contains('DARTBREW_AZAHAR')),
          ),
        ),
      );
    });

    test('quoted sdmc_directory, XDG_DATA_HOME, missing home, and unsafe '
        'config/user entries', () {
      final dir = _temp().path;
      final home = _mkdir(p.join(dir, 'home'));
      final xdg = _mkdir(p.join(dir, 'xdg'));
      final custom = p.join(dir, 'quoted sdmc');
      _emuIni(p.join(xdg, 'azahar-emu'), '"$custom"');

      expect(
        azaharSdmc(
          'azahar',
          _host('linux', dir, {'HOME': home, 'XDG_DATA_HOME': xdg}),
        ),
        p.normalize(custom),
      );

      expect(
        () => azaharSdmc('azahar', _host('linux', dir, const {})),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            contains('DARTBREW_AZAHAR_SDMC'),
          ),
        ),
      );

      // Non-regular emu.ini (directory) is ignored.
      final appData = p.join(dir, 'Roaming');
      _mkdir(p.join(appData, 'Azahar', 'config', 'emu.ini'));
      expect(
        azaharSdmc('azahar.exe', _host('windows', dir, {'APPDATA': appData})),
        p.join(appData, 'Azahar', 'sdmc'),
      );

      // Symlinked config/, emu.ini, and cwd/user (skip if OS forbids links).
      final targetDir = _mkdir(p.join(dir, 'target'));
      final targetFile = File(p.join(targetDir, 'emu.ini'))
        ..writeAsStringSync(
          '[Data Storage]\nuse_custom_storage=true\nsdmc_directory=evil\n',
        );
      void createDirLink(String linkPath, String targetPath) {
        if (Platform.isWindows) {
          final res = Process.runSync('cmd', [
            '/c',
            'mklink',
            '/J',
            linkPath,
            targetPath,
          ]);
          expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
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

      final symUser = _mkdir(
        p.join(dir, 'sym-cfg-home', '.local', 'share', 'azahar-emu'),
      );
      createDirLink(p.join(symUser, 'config'), targetDir);
      expect(
        azaharSdmc(
          'azahar',
          _host('linux', dir, {'HOME': p.join(dir, 'sym-cfg-home')}),
        ),
        p.join(symUser, 'sdmc'),
      );

      final cwd = _mkdir(p.join(dir, 'sym-cwd'));
      createDirLink(p.join(cwd, 'user'), targetDir);
      final exe = p.join(dir, 'bin', 'azahar');
      expect(
        azaharWorkingDirectory(exe, _host('linux', cwd, {'HOME': home})),
        p.dirname(exe),
      );

      final symIniHome = _mkdir(p.join(dir, 'sym-ini-home'));
      final symIniUser = _mkdir(
        p.join(symIniHome, '.local', 'share', 'azahar-emu', 'config'),
      );
      final symIniPath = p.join(symIniUser, 'emu.ini');
      var fileLinkCreated = false;
      try {
        Link(symIniPath).createSync(targetFile.path);
        fileLinkCreated = true;
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        // File symlinks may require elevation on Windows.
      }
      if (fileLinkCreated) {
        expect(
          azaharSdmc('azahar', _host('linux', dir, {'HOME': symIniHome})),
          p.join(symIniHome, '.local', 'share', 'azahar-emu', 'sdmc'),
        );
      }
    });

    test('nothing found names --azahar and DARTBREW_AZAHAR', () {
      expect(
        () => locateAzahar(_host(Platform.operatingSystem, _temp().path)),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            allOf(contains('--azahar'), contains('DARTBREW_AZAHAR')),
          ),
        ),
      );
    });
  });

  test('the cfg is the eight schema-2 identity lines with environment=azahar '
      'then the host line', () {
    final identity = RunIdentity(
      schema: 2,
      runId: 'a' * 32,
      fixture: 'hello',
      mode: BuildMode.jit,
      compatibility: 'b' * 64,
      artifactSha256: 'c' * 64,
      buildId: 'd' * 64,
      environment: RunEnvironment.azahar,
    );
    expect(
      identity.runConfig(
        host: (address: InternetAddress.loopbackIPv4, port: 17491),
      ),
      'schema=2\n'
      'run_id=${'a' * 32}\n'
      'fixture=hello\n'
      'mode=jit\n'
      'compatibility=${'b' * 64}\n'
      'artifact_sha256=${'c' * 64}\n'
      'build_id=${'d' * 64}\n'
      'environment=azahar\n'
      'host=127.0.0.1:17491\n',
    );
  });

  test('a fake Azahar that connects back passes, exits 0, gets a schema-2 '
      'cfg and is closed afterwards', () async {
    final dir = _temp();
    final sdmc = p.join(dir.path, 'sdmc');
    final azahar = FakeAzahar.create(
      dir,
      sdmc: sdmc,
      mode: FakeAzaharMode.socket,
    );
    final r = await _run(
      ['--azahar', azahar.script.path],
      environment: {'DARTBREW_AZAHAR_SDMC': sdmc},
    );

    expect(r.code, 0, reason: r.err);
    expect(r.out, 'hello:42\n');
    expect(r.err, contains('in Azahar'));
    await _expectClosed(r.azahar);
    // AzaharDevice.dispose() removes ctr-runtime-run.cfg after the run.
    expect(File(p.join(sdmc, 'ctr-runtime-run.cfg')).existsSync(), isFalse);
    final cfg = r.cfgAtLaunch ?? fail('ctr-runtime-run.cfg was not captured');
    expect(cfg.map((l) => l.split('=').first), [
      'schema',
      'run_id',
      'fixture',
      'mode',
      'compatibility',
      'artifact_sha256',
      'build_id',
      'environment',
      'host',
      'host_tls',
    ]);
    expect(cfg.first, 'schema=2');
    expect(cfg[7], 'environment=azahar');
    expect(cfg[8], 'host=127.0.0.1:${r.hostPort}');
    expect(cfg[9], matches(RegExp(r'^host_tls=[0-9a-f]{64}$')));
    expect(cfg[3], 'mode=aot');
    final runId = cfg[1].split('=').last;
    expect(azahar.appArgument, p.join(sdmc, 'dartbrew-azahar', '$runId.3dsx'));
    expect(File(azahar.appArgument).existsSync(), isFalse);
  });

  test('--mode jit in Azahar is a usage error before building, because JIT '
      'needs Luma3DS', () async {
    final dir = _temp();
    final sdmc = p.join(dir.path, 'sdmc');
    final azahar = FakeAzahar.create(
      dir,
      sdmc: sdmc,
      mode: FakeAzaharMode.socket,
    );
    await expectLater(
      _run(
        ['--azahar', azahar.script.path, '--mode', 'jit'],
        environment: {'DARTBREW_AZAHAR_SDMC': sdmc},
      ),
      throwsA(
        isA<UsageException>().having(
          (e) => e.message,
          'message',
          allOf(contains('JIT needs Luma3DS'), contains('--mode aot')),
        ),
      ),
    );
    expect(Directory(sdmc).existsSync(), isFalse);
  });

  test('a fake Azahar that never connects falls back to the journal, '
      'ignores older run IDs and exits with the journal\'s verdict', () async {
    final dir = _temp();
    final sdmc = _mkdir(p.join(dir.path, 'sdmc'));
    File(
      p.join(sdmc, 'ctr-runtime.log'),
    ).writeAsStringSync('CTR_RUNTIME {"run_id":"old","event":"begin"}\n');
    final azahar = FakeAzahar.create(
      dir,
      sdmc: sdmc,
      mode: FakeAzaharMode.journal,
    );
    final r = await _run(
      ['--azahar', azahar.script.path],
      environment: {'DARTBREW_AZAHAR_SDMC': sdmc},
      deadlines: const RunDeadlines(
        connect: Duration(seconds: 3),
        idle: Duration(seconds: 1),
      ),
    );

    expect(r.code, 0, reason: r.err);
    expect(r.out, 'from the journal\n');
    await _expectClosed(r.azahar);
  });

  for (final (mode, outcome, expectedCode) in [
    (FakeAzaharMode.disconnected, 'pass', 0),
    (FakeAzaharMode.disconnected, 'fail', 255),
    (FakeAzaharMode.idle, 'pass', 0),
    (FakeAzaharMode.conflict, 'pass', null),
  ]) {
    test('journal recovery after ${mode.name}, terminal $outcome', () async {
      final dir = _temp();
      final sdmc = _mkdir(p.join(dir.path, 'sdmc'));
      final azahar = FakeAzahar.create(
        dir,
        sdmc: sdmc,
        mode: mode,
        journalOutcome: outcome,
      );
      final r = await _run(
        ['--azahar', azahar.script.path],
        environment: {'DARTBREW_AZAHAR_SDMC': sdmc},
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 8),
          idle: Duration(seconds: 1),
          timeout: Duration(seconds: 16),
        ),
      );
      if (expectedCode == null) {
        expect(r.code, isNot(0));
        expect(r.out, 'first\n');
      } else {
        expect(r.code, expectedCode, reason: r.err);
        expect(r.out, 'first\nsecond\n');
      }
      await _expectClosed(r.azahar);
    });
  }

  test('a failing run read from the journal exits 255', () async {
    final dir = _temp();
    final sdmc = p.join(dir.path, 'sdmc');
    final azahar = FakeAzahar.create(
      dir,
      sdmc: sdmc,
      mode: FakeAzaharMode.journal,
      journalOutcome: 'fail',
    );
    final r = await _run(
      ['--azahar', azahar.script.path],
      environment: {'DARTBREW_AZAHAR_SDMC': sdmc},
      deadlines: const RunDeadlines(
        connect: Duration(seconds: 3),
        idle: Duration(seconds: 1),
      ),
    );

    expect(r.code, 255, reason: r.err);
    expect(r.out, 'from the journal\n');
    await _expectClosed(r.azahar);
  });

  test('a missing Azahar exits 1 naming --azahar and DARTBREW_AZAHAR before '
      'building', () async {
    final r = await _run([]);

    expect(r.code, 1);
    expect(r.err, contains('--azahar'));
    expect(r.err, contains('DARTBREW_AZAHAR'));
    expect(r.azahar, isNull);
  });

  test('a missing --azahar path exits 1 naming it', () async {
    final missing = p.join(_temp().path, 'nope', 'azahar.exe');
    final r = await _run(['--azahar', missing]);

    expect(r.code, 1);
    expect(r.err, contains(missing));
  });

  group('AzaharDevice safety and journal truncation', () {
    test('rejects malformed runId and non-regular/symlinked paths', () async {
      final dir = _temp();
      final app = File(p.join(dir.path, 'app.3dsx'))..writeAsStringSync('3dsx');
      final badId = RunIdentity(
        schema: 2,
        runId: '../escape',
        fixture: 'hello',
        mode: BuildMode.aot,
        compatibility: 'b' * 64,
        artifactSha256: 'c' * 64,
        buildId: 'd' * 64,
        environment: RunEnvironment.azahar,
      );
      final sdmc = _mkdir(p.join(dir.path, 'sdmc'));
      final device = AzaharDevice(
        executable: 'azahar',
        sdmc: sdmc,
        start:
            (
              _,
              _, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) => throw StateError('should not start'),
      );
      await expectLater(
        device.launch(app, badId, 17491),
        throwsA(isA<DartbrewException>()),
      );
      expect(File(p.join(sdmc, 'ctr-runtime-run.cfg')).existsSync(), isFalse);

      final goodId = RunIdentity(
        schema: 2,
        runId: 'a' * 32,
        fixture: 'hello',
        mode: BuildMode.aot,
        compatibility: 'b' * 64,
        artifactSha256: 'c' * 64,
        buildId: 'd' * 64,
        environment: RunEnvironment.azahar,
      );
      // Non-regular cfg file (directory).
      final badCfgSdmc = _mkdir(p.join(dir.path, 'bad-cfg-sdmc'));
      _mkdir(p.join(badCfgSdmc, 'ctr-runtime-run.cfg'));
      await expectLater(
        AzaharDevice(
          executable: 'azahar',
          sdmc: badCfgSdmc,
        ).launch(app, goodId, 17491),
        throwsA(isA<DartbrewException>()),
      );

      // Symlinked/junctioned sdmc and dartbrew-azahar/, plus file symlinks
      // for cfg and journal when host permits.
      final targetDir = _mkdir(p.join(dir.path, 'target'));
      final targetFile = File(p.join(targetDir, 'file'))..writeAsStringSync('');
      void createDirLink(String linkPath, String targetPath) {
        if (Platform.isWindows) {
          final res = Process.runSync('cmd', [
            '/c',
            'mklink',
            '/J',
            linkPath,
            targetPath,
          ]);
          expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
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

      final symSdmc = p.join(dir.path, 'sym-sdmc');
      createDirLink(symSdmc, targetDir);
      await expectLater(
        AzaharDevice(
          executable: 'azahar',
          sdmc: symSdmc,
        ).launch(app, goodId, 17491),
        throwsA(isA<DartbrewException>()),
      );
      final symAppSdmc = _mkdir(p.join(dir.path, 'sym-app-sdmc'));
      createDirLink(p.join(symAppSdmc, 'dartbrew-azahar'), targetDir);
      await expectLater(
        AzaharDevice(
          executable: 'azahar',
          sdmc: symAppSdmc,
        ).launch(app, goodId, 17491),
        throwsA(isA<DartbrewException>()),
      );
      expect(
        File(p.join(symAppSdmc, 'ctr-runtime-run.cfg')).existsSync(),
        isFalse,
      );

      final symCfgSdmc = _mkdir(p.join(dir.path, 'sym-cfg-sdmc'));
      final symCfgPath = p.join(symCfgSdmc, 'ctr-runtime-run.cfg');
      var fileLinkCreated = false;
      try {
        Link(symCfgPath).createSync(targetFile.path);
        fileLinkCreated = true;
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        // File symlinks may require elevation on Windows.
      }
      if (fileLinkCreated) {
        await expectLater(
          AzaharDevice(
            executable: 'azahar',
            sdmc: symCfgSdmc,
          ).launch(app, goodId, 17491),
          throwsA(isA<DartbrewException>()),
        );
        final symLogSdmc = _mkdir(p.join(dir.path, 'sym-log-sdmc'));
        Link(p.join(symLogSdmc, 'ctr-runtime.log')).createSync(targetFile.path);
        await expectLater(
          AzaharDevice(
            executable: 'azahar',
            sdmc: symLogSdmc,
          ).launch(app, goodId, 17491),
          throwsA(isA<DartbrewException>()),
        );
        expect(
          File(p.join(symLogSdmc, 'ctr-runtime-run.cfg')).existsSync(),
          isFalse,
        );
      }
    });

    test('resets read offset to 0 when journal file is truncated', () async {
      final dir = _temp();
      final sdmc = _mkdir(p.join(dir.path, 'sdmc'));
      final journalFile = File(p.join(sdmc, 'ctr-runtime.log'))
        ..writeAsStringSync('0123456789' * 10);
      final app = File(p.join(dir.path, 'app.3dsx'))..writeAsStringSync('3dsx');
      final exitCompleter = Completer<int>();
      final device = AzaharDevice(
        executable: 'azahar',
        sdmc: sdmc,
        pollInterval: const Duration(milliseconds: 20),
        start:
            (
              _,
              _, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async => _ControlledProcess(exitCompleter),
      );
      final identity = RunIdentity(
        schema: 2,
        runId: 'b' * 32,
        fixture: 'trunc',
        mode: BuildMode.aot,
        compatibility: 'b' * 64,
        artifactSha256: 'c' * 64,
        buildId: 'd' * 64,
        environment: RunEnvironment.azahar,
      );
      await device.launch(app, identity, 17491);
      // Replace the journal with shorter content after launch recorded offset 100.
      journalFile.writeAsStringSync('short\n');
      final chunks = <int>[];
      final done = Completer<void>();
      final sub = device.journal().listen((chunk) {
        chunks.addAll(chunk);
        if (!done.isCompleted) done.complete();
      });
      await done.future.timeout(const Duration(seconds: 5));
      await sub.cancel();
      if (!exitCompleter.isCompleted) exitCompleter.complete(0);
      await device.dispose();
      expect(File(p.join(sdmc, 'ctr-runtime-run.cfg')).existsSync(), isFalse);
      expect(String.fromCharCodes(chunks), 'short\n');
    });
  });
}

final class _ControlledProcess implements Process {
  final Completer<int> _exit;
  _ControlledProcess(this._exit);
  @override
  Future<int> get exitCode => _exit.future;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  IOSink get stdin => throw UnsupportedError('unused');
  @override
  int get pid => 0;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exit.isCompleted) _exit.complete(0);
    return true;
  }
}

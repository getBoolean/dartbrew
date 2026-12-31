import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartbrew/src/device/run_identity.dart';
import 'package:dartbrew/src/process/process.dart';
import 'package:dartbrew/src/targets/ctr/netloader.dart';
import 'package:dartbrew/src/targets/ctr/paired_link.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:dartbrew/src/targets/ctr/test_entrypoint.dart';
import 'package:dartbrew/src/device/device.dart';
import 'package:dartbrew/src/test_runner/classify.dart';
import 'package:dartbrew/src/test_runner/hybrid_host.dart';
import 'package:dartbrew/src/test_runner/reporter.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/test_folder.dart';

void _writeFile(String root, String relativePath, String contents) {
  File(p.join(root, relativePath))
    ..createSync(recursive: true)
    ..writeAsStringSync(contents);
}

Future<({String project, String helperPkg})> _createHybridProject() async {
  final base = testFolder('hybrid-host-').resolveSymbolicLinksSync();
  final project = p.join(base, 'app');
  final helperPkg = p.join(base, 'helper_pkg');

  _writeFile(helperPkg, 'pubspec.yaml', '''
name: helper_pkg
environment:
  sdk: '>=3.0.0 <4.0.0'
''');
  _writeFile(helperPkg, 'lib/pkg_hybrid.dart', '''
import 'package:stream_channel/stream_channel.dart';

void hybridMain(StreamChannel<dynamic> channel, Object? message) {
  channel.sink.add('pkg:\$message');
  channel.sink.close();
}
''');

  _writeFile(project, 'pubspec.yaml', '''
name: sample
environment:
  sdk: '>=3.0.0 <4.0.0'
dependencies:
  helper_pkg:
    path: ../helper_pkg
dev_dependencies:
  test: 1.33.0
''');
  _writeFile(project, 'tool/root_hybrid.dart', '''
import 'package:stream_channel/stream_channel.dart';

void hybridMain(StreamChannel<dynamic> channel) {
  channel.sink.add('root-ok');
  channel.sink.close();
}
''');
  _writeFile(project, 'test/echo_hybrid.dart', '''
import 'dart:async';
import 'package:stream_channel/stream_channel.dart';

void hybridMain(StreamChannel<dynamic> channel, Object? message) {
  print('hybrid-print:\$message');
  channel.sink.add('init:\$message');
  channel.stream.listen((Object? data) {
    if (data == 'boom') {
      throw StateError('worker-exploded');
    }
    if (data == 'done') {
      channel.sink.close();
      return;
    }
    channel.sink.add('echo:\$data');
  });
}
''');
  _writeFile(project, 'test/stay_hybrid.dart', '''
import 'dart:io';
import 'package:stream_channel/stream_channel.dart';

void hybridMain(StreamChannel<dynamic> channel, Object? pidFile) {
  File(pidFile as String).writeAsStringSync('\$pid');
  channel.sink.add('alive');
}
''');

  // Build .dart_tool/package_config.json directly from this package's already
  // resolved package config (adding helper_pkg) so the test does not wait on
  // a full offline pub solve.
  final hostConfigFile = File(p.join('.dart_tool', 'package_config.json'));
  final hostConfig =
      jsonDecode(hostConfigFile.readAsStringSync()) as Map<String, Object?>;
  final hostBaseUri = hostConfigFile.parent.uri;
  final packages = <Map<String, Object?>>[
    for (final raw in hostConfig['packages'] as List<Object?>)
      if ((raw as Map<String, Object?>)['name'] != 'dartbrew')
        {
          ...raw,
          'rootUri': Uri.parse(raw['rootUri'] as String).hasScheme
              ? raw['rootUri']
              : hostBaseUri.resolve(raw['rootUri'] as String).toString(),
        },
    {
      'name': 'sample',
      'rootUri': Uri.directory(project).toString(),
      'packageUri': 'lib/',
      'languageVersion': '3.0',
    },
    {
      'name': 'helper_pkg',
      'rootUri': Uri.directory(helperPkg).toString(),
      'packageUri': 'lib/',
      'languageVersion': '3.0',
    },
  ];
  _writeFile(
    project,
    '.dart_tool/package_config.json',
    jsonEncode({'configVersion': 2, 'packages': packages}),
  );
  return (project: project, helperPkg: helperPkg);
}

Future<RawServerSocket> _startHostServer(HybridTestHost host) async {
  final server = await RawServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(server.close);
  addTearDown(host.dispose);
  final sub = server.listen((raw) {
    final connection = RawPeerConnection(raw);
    final buffer = <int>[];
    var authed = false;
    late final StreamSubscription<Uint8List> s;
    s = connection.stream.listen((chunk) {
      if (authed) return;
      final nl = chunk.indexOf(0x0a);
      if (nl < 0) {
        buffer.addAll(chunk);
        return;
      }
      buffer.addAll(chunk.sublist(0, nl));
      final line = utf8.decode(buffer);
      if (!host.authenticate(line)) {
        s.cancel();
        connection.destroy();
        return;
      }
      authed = true;
      final remainder = nl + 1 < chunk.length
          ? chunk.sublist(nl + 1)
          : const <int>[];
      final controller = StreamController<Uint8List>();
      s.onData((c) {
        if (!controller.isClosed) controller.add(c);
      });
      s.onDone(() {
        if (!controller.isClosed) controller.close();
      });
      s.onError((Object e, StackTrace st) {
        if (!controller.isClosed) controller.addError(e, st);
      });
      host.accept(connection, remainder, controller.stream);
    });
  });
  addTearDown(sub.cancel);
  return server;
}

void main() {
  test(
    'classifyUnsupported no longer flags spawnHybridUri or spawnHybridCode',
    () {
      expect(
        classifyUnsupported(
          "Unsupported operation: Can't connect to the test runner.\n"
          'spawnHybridUri() is currently only supported within "dart test".',
        ),
        isNull,
      );
      expect(classifyUnsupported('spawnHybridCode failed'), isNull);
    },
  );

  group('RunIdentity hybrid coordinate and caps', () {
    test('never leaks hybrid token into run.json or begin matching', () {
      final token = generateHybridToken();
      final identity = RunIdentity(
        schema: 2,
        runId: 'a' * 32,
        fixture: 'hybrid-test',
        mode: BuildMode.jit,
        compatibility: 'b' * 64,
        artifactSha256: 'c' * 64,
        buildId: 'd' * 64,
        environment: RunEnvironment.hardware,
        hybrid: HybridLaunchOptions(token: token, port: 17491),
      );
      final dir = testFolder('hybrid-run-json-');
      identity.writeRunRecord(dir.path);
      final runJson = File(p.join(dir.path, 'run.json')).readAsStringSync();
      expect(runJson, isNot(contains(token)));
      expect(runJson, isNot(contains('dartbrew-hybrid')));
      expect(
        identity.matchesBegin({
          'schema': 2,
          'run_id': 'a' * 32,
          'fixture': 'hybrid-test',
          'mode': 'jit',
          'compatibility': 'b' * 64,
          'artifact_sha256': 'c' * 64,
          'build_id': 'd' * 64,
          'environment': 'hardware',
        }),
        isTrue,
      );
      final azaharCfg = identity.runConfig(
        host: (address: InternetAddress.loopbackIPv4, port: 17491),
      );
      expect(azaharCfg, contains('args='));
    });

    test('worst-case hybrid argv fits Rosalina 1024-byte and netloader '
        '3072-byte caps', () {
      final identity = RunIdentity(
        schema: 2,
        runId: '0' * 32,
        fixture: 'f' * 64,
        mode: BuildMode.jit,
        compatibility: '0' * 64,
        artifactSha256: '0' * 64,
        buildId: '0' * 64,
        environment: RunEnvironment.hardware,
        hybrid: HybridLaunchOptions(token: 'a' * 64, port: 65535),
      );
      final args = identity.launcherArguments(
        65535,
        hybridHost: '255.255.255.255',
      );
      expect(() => validateRosalinaArguments(args), returnsNormally);
      expect(
        () => encodeArgv(['sdmc:/3ds/dartbrew-test-jit.3dsx', ...args]),
        returnsNormally,
      );
    });

    test('HybridLaunchOptions serializes plaintext and TLS-pinned peer '
        'coordinates for runtime resolution', () {
      final token = 'b' * 64;
      final identity = RunIdentity(
        schema: 2,
        runId: '0' * 32,
        fixture: 'app',
        mode: BuildMode.jit,
        compatibility: '0' * 64,
        artifactSha256: '0' * 64,
        buildId: '0' * 64,
        environment: RunEnvironment.hardware,
        arguments: ['user-arg'],
        hybrid: HybridLaunchOptions(token: token, port: 17491),
      );
      final raw = identity.launcherArguments(17491);
      final encoded = raw
          .singleWhere((a) => a.startsWith('--ctr-args='))
          .substring('--ctr-args='.length);
      final padded = encoded.padRight(
        encoded.length + (4 - encoded.length % 4) % 4,
        '=',
      );
      final decoded =
          (jsonDecode(utf8.decode(base64Url.decode(padded))) as List)
              .cast<String>();
      expect(decoded, ['user-arg', '--dartbrew-hybrid=peer:17491:$token']);

      // 4-part TLS hybrid coordinate preserves the fingerprint suffix.
      final pin = 'c' * 64;
      final tlsIdentity = RunIdentity(
        schema: 2,
        runId: '0' * 32,
        fixture: 'app',
        mode: BuildMode.jit,
        compatibility: '0' * 64,
        artifactSha256: '0' * 64,
        buildId: '0' * 64,
        environment: RunEnvironment.hardware,
        hostTlsSha256: pin,
        hybrid: HybridLaunchOptions(
          token: token,
          port: 17491,
          tlsFingerprint: pin,
        ),
      );
      final tlsRaw = tlsIdentity.launcherArguments(17491);
      expect(tlsRaw, contains('--ctr-host-tls=$pin'));
      final tlsEncoded = tlsRaw
          .singleWhere((a) => a.startsWith('--ctr-args='))
          .substring('--ctr-args='.length);
      final tlsPadded = tlsEncoded.padRight(
        tlsEncoded.length + (4 - tlsEncoded.length % 4) % 4,
        '=',
      );
      final tlsDecoded =
          (jsonDecode(utf8.decode(base64Url.decode(tlsPadded))) as List)
              .cast<String>();
      expect(tlsDecoded, ['--dartbrew-hybrid=peer:17491:$token:$pin']);
      expect(
        tlsIdentity.runConfig(
          host: (address: InternetAddress.loopbackIPv4, port: 17491),
        ),
        contains('host_tls=$pin\n'),
      );
    });
  });

  group('URI validation and security', () {
    test('rejects file escape, symlink escape, relative escape, and oversized '
        'data URI', () {
      final base = testFolder('hybrid-sec-').resolveSymbolicLinksSync();
      final project = p.join(base, 'project');
      final outside = p.join(base, 'outside');
      final tempDir = Directory(p.join(base, 'tmp'))..createSync();
      _writeFile(project, 'test/a_test.dart', '');
      _writeFile(project, 'test/ok.dart', 'void hybridMain(c) {}');
      _writeFile(outside, 'secret.dart', 'void hybridMain(c) {}');

      // Absolute file: outside project.
      expect(
        () => resolveHybridUri(
          rawUrl: Uri.file(p.join(outside, 'secret.dart')).toString(),
          projectRoot: project,
          tempDirectory: tempDir,
        ),
        throwsA(isA<FormatException>()),
      );

      // Relative traversal outside project.
      expect(
        () => resolveHybridUri(
          rawUrl: '../../outside/secret.dart',
          projectRoot: project,
          tempDirectory: tempDir,
          suitePath: 'test/a_test.dart',
        ),
        throwsA(isA<FormatException>()),
      );

      // Symlinked directory escape (junction on Windows).
      final linkDir = p.join(project, 'test', 'linked_out');
      if (Platform.isWindows) {
        final res = Process.runSync('cmd', [
          '/c',
          'mklink',
          '/J',
          linkDir,
          outside,
        ]);
        expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
      } else {
        Link(linkDir).createSync(outside);
      }
      addTearDown(() {
        if (FileSystemEntity.typeSync(linkDir, followLinks: false) ==
            FileSystemEntityType.link) {
          Link(linkDir).deleteSync();
        }
      });
      expect(
        () => resolveHybridUri(
          rawUrl: 'linked_out/secret.dart',
          projectRoot: project,
          tempDirectory: tempDir,
          suitePath: 'test/a_test.dart',
        ),
        throwsA(isA<FormatException>()),
      );

      // data: URI > 1 MiB.
      final oversized = Uri.dataFromString(
        'a' * (hybridMaxDataUriBytes + 1),
        encoding: utf8,
        mimeType: 'application/dart',
      ).toString();
      expect(
        () => resolveHybridUri(
          rawUrl: oversized,
          projectRoot: project,
          tempDirectory: tempDir,
        ),
        throwsA(isA<FormatException>()),
      );

      // Wrong mime type.
      final wrongMime = Uri.dataFromString(
        'void hybridMain(c) {}',
        encoding: utf8,
        mimeType: 'text/plain',
      ).toString();
      expect(
        () => resolveHybridUri(
          rawUrl: wrongMime,
          projectRoot: project,
          tempDirectory: tempDir,
        ),
        throwsA(isA<FormatException>()),
      );

      // package: URI with authority, query, or fragment.
      for (final badPkg in const [
        'package://host/pkg/a.dart',
        'package:pkg/a.dart?x=1',
        'package:pkg/a.dart#frag',
      ]) {
        expect(
          () => resolveHybridUri(
            rawUrl: badPkg,
            projectRoot: project,
            tempDirectory: tempDir,
          ),
          throwsA(isA<FormatException>()),
          reason: badPkg,
        );
      }

      // Relative file: URI fails with FormatException instead of UnsupportedError.
      expect(
        () => resolveHybridUri(
          rawUrl: 'file:relative.dart',
          projectRoot: project,
          tempDirectory: tempDir,
        ),
        throwsA(isA<FormatException>()),
      );

      // Absolute suitePath is rejected before probing filesystem.
      expect(
        () => resolveHybridUri(
          rawUrl: 'ok.dart',
          projectRoot: project,
          tempDirectory: tempDir,
          suitePath: p.join(outside, 'secret.dart'),
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects symlinked/junctioned .dart_tool directory', () {
      final base = testFolder('hybrid-dart-tool-').resolveSymbolicLinksSync();
      final project = p.join(base, 'project');
      final realTool = p.join(base, 'real_tool');
      final tempDir = Directory(p.join(base, 'tmp'))..createSync();
      _writeFile(project, 'test/ok.dart', 'void hybridMain(c) {}');
      _writeFile(
        realTool,
        'package_config.json',
        jsonEncode({'configVersion': 2, 'packages': const <Object?>[]}),
      );
      final linkTool = p.join(project, '.dart_tool');
      if (Platform.isWindows) {
        final res = Process.runSync('cmd', [
          '/c',
          'mklink',
          '/J',
          linkTool,
          realTool,
        ]);
        expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
      } else {
        Link(linkTool).createSync(realTool);
      }
      addTearDown(() {
        if (FileSystemEntity.typeSync(linkTool, followLinks: false) ==
            FileSystemEntityType.link) {
          Link(linkTool).deleteSync();
        }
      });

      expect(
        () => resolveHybridUri(
          rawUrl: 'package:sample/a.dart',
          projectRoot: project,
          tempDirectory: tempDir,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => resolveHybridUri(
          rawUrl: 'ok.dart',
          projectRoot: project,
          tempDirectory: tempDir,
          suitePath: 'test/a_test.dart',
        ),
        throwsA(isA<FileSystemException>()),
      );
    });
  });

  group('live HybridTestHost execution', () {
    late String project;

    setUpAll(() async {
      final created = await _createHybridProject();
      project = created.project;
    });

    test('runs spawnHybridUri (relative, root-relative, package, print, error, '
        'stayAlive: false) and spawnHybridCode end-to-end via generated '
        'test entrypoint', () async {
      final tempRoot = testFolder('hybrid-e2e-tmp-');
      final pidFile = p.join(tempRoot.path, 'stay.pid');
      _writeFile(project, 'test/hybrid_e2e_test.dart', '''
import 'dart:async';
import 'package:test/test.dart';
import 'package:test_api/backend.dart' show RemoteException;

void main() {
  test('relative echo and print', () async {
    final channel = spawnHybridUri('echo_hybrid.dart', message: 'hi');
    final iterator = StreamIterator<Object?>(channel.stream);
    expect(await iterator.moveNext(), isTrue);
    expect(iterator.current, 'init:hi');
    channel.sink.add('ping');
    expect(await iterator.moveNext(), isTrue);
    expect(iterator.current, 'echo:ping');
    channel.sink.add('done');
    await iterator.cancel();
  });

  test('worker error serializes as RemoteException', () async {
    final channel = spawnHybridUri('echo_hybrid.dart', message: 'err');
    final iterator = StreamIterator<Object?>(channel.stream);
    expect(await iterator.moveNext(), isTrue);
    expect(iterator.current, 'init:err');
    channel.sink.add('boom');
    await expectLater(
      iterator.moveNext(),
      throwsA(isA<RemoteException>().having(
        (e) => e.toString(),
        'toString',
        contains('worker-exploded'),
      )),
    );
    await iterator.cancel();
  });

  test('root-relative URI resolves against project root', () async {
    final channel = spawnHybridUri('/tool/root_hybrid.dart');
    expect(await channel.stream.first, 'root-ok');
  });

  test('package URI resolves via package_config', () async {
    final channel = spawnHybridUri(
      'package:helper_pkg/pkg_hybrid.dart',
      message: 'world',
    );
    expect(await channel.stream.first, 'pkg:world');
  });

  test('spawnHybridCode runs inline dart code', () async {
    final channel = spawnHybridCode("""
import 'package:stream_channel/stream_channel.dart';
void hybridMain(StreamChannel<dynamic> channel, Object? message) {
  channel.sink.add('code:' + message.toString());
  channel.sink.close();
}
""", message: 42);
    expect(await channel.stream.first, 'code:42');
  });

  test('stayAlive: false tears down worker at test end', () async {
    final channel = spawnHybridUri(
      'stay_hybrid.dart',
      message: ${jsonEncode(pidFile)},
      stayAlive: false,
    );
    expect(await channel.stream.first, 'alive');
  });
}
''');

      final entry = writeTestEntrypoint(
        project: project,
        testFiles: [p.join(project, 'test', 'hybrid_e2e_test.dart')],
        config: const TestEntrypointConfig(enableHybrid: true),
      );
      final host = HybridTestHost(
        projectRoot: project,
        dartExecutable: Platform.resolvedExecutable,
        tempRoot: tempRoot,
      );
      final server = await _startHostServer(host);

      final proc = await Process.start(Platform.resolvedExecutable, [
        'run',
        entry.path,
        '--dartbrew-hybrid=127.0.0.1:${server.port}:${host.token}',
      ], workingDirectory: project);
      final stdoutBuf = StringBuffer();
      final stderrBuf = StringBuffer();
      proc.stdout.transform(utf8.decoder).listen(stdoutBuf.write);
      proc.stderr.transform(utf8.decoder).listen(stderrBuf.write);
      final exit = await proc.exitCode.timeout(
        const Duration(seconds: 25),
        onTimeout: () {
          proc.kill();
          fail('Timed out.\nSTDOUT:\n$stdoutBuf\nSTDERR:\n$stderrBuf');
        },
      );
      expect(exit, 0, reason: '$stdoutBuf\n$stderrBuf');
      final out = StringBuffer();
      final session = TestSession(
        CompactRenderer(out),
        elapsed: () => Duration.zero,
      )..begin(1);
      session.addOutput(stdoutBuf.toString());
      expect(session.deviceDone, isTrue);
      final exitCode = session.finish();
      expect(exitCode, 0, reason: out.toString());
      expect(out.toString(), contains('hybrid-print:hi'));
      expect(File(pidFile).existsSync(), isTrue);
      expect(host.activeWorkerCount, 0);
    });

    test('rejects 17th concurrent worker cleanly and drops >4 MiB frame '
        'without crashing host', () async {
      final tempRoot = testFolder('hybrid-limits-tmp-');
      final host = HybridTestHost(
        projectRoot: project,
        dartExecutable: Platform.resolvedExecutable,
        tempRoot: tempRoot,
        maxFrameBytes: 4 * 1024 * 1024,
      );
      final server = await _startHostServer(host);

      // Connect and spawn 17 workers; 17th must be rejected with serialized error.
      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
      );
      addTearDown(client.destroy);
      final rejected = Completer<Map<String, Object?>>();
      client
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            final msg = jsonDecode(line) as List;
            if (msg[0] == 34 && msg.length == 2) {
              rejected.complete((msg[1] as Map).cast<String, Object?>());
            }
          });
      client.write('$hybridAuthPrefix${host.token}\n');
      for (var i = 0; i < 17; i++) {
        final channelId = i * 2 + 1;
        client.write(
          '${jsonEncode([
            0,
            {'type': 'spawn-hybrid-uri', 'url': 'stay_hybrid.dart', 'suitePath': 'test/a_test.dart', 'channel': channelId, 'message': p.join(tempRoot.path, 'w$i.pid')},
          ])}\n',
        );
      }
      await client.flush();
      final errEvent = await rejected.future.timeout(
        const Duration(seconds: 10),
      );
      expect(errEvent['type'], 'error');
      expect(
        (errEvent['error'] as Map)['toString'],
        contains('Too many concurrent hybrid workers'),
      );
      expect(host.activeWorkerCount, 16);

      // Dispose terminates all 16 active workers and removes temp dirs.
      await host.dispose();
      expect(host.activeWorkerCount, 0);
      expect(tempRoot.listSync().whereType<Directory>(), isEmpty);

      // Oversized frame test on a fresh host drops socket cleanly.
      final frameHost = HybridTestHost(
        projectRoot: project,
        dartExecutable: Platform.resolvedExecutable,
        tempRoot: tempRoot,
        maxFrameBytes: 1024,
      );
      final frameServer = await _startHostServer(frameHost);
      final bad = await Socket.connect(
        InternetAddress.loopbackIPv4,
        frameServer.port,
      );
      final closed = Completer<void>();
      bad.listen(
        (_) {},
        onDone: () {
          if (!closed.isCompleted) closed.complete();
        },
        onError: (Object _) {
          if (!closed.isCompleted) closed.complete();
        },
      );
      bad.write('$hybridAuthPrefix${frameHost.token}\n');
      bad.write('x' * 2048);
      await bad.flush();
      await closed.future.timeout(const Duration(seconds: 5));
    });

    test(
      'handles BuildToolWorker stdin UnsupportedError without crashing host',
      () async {
        final tempRoot = testFolder('hybrid-tool-worker-');
        await BuildProcesses.scoped(startProcess, (scoped) async {
          final host = HybridTestHost(
            projectRoot: project,
            dartExecutable: Platform.resolvedExecutable,
            start: scoped.start,
            tempRoot: tempRoot,
          );
          final server = await _startHostServer(host);
          final client = await Socket.connect(
            InternetAddress.loopbackIPv4,
            server.port,
          );
          addTearDown(client.destroy);
          final errorMsg = Completer<Map<String, Object?>>();
          client
              .cast<List<int>>()
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .listen((line) {
                final msg = jsonDecode(line) as List;
                if (msg[0] == 2 && msg.length == 2 && !errorMsg.isCompleted) {
                  errorMsg.complete((msg[1] as Map).cast<String, Object?>());
                }
              });
          client.write(
            '$hybridAuthPrefix${host.token}\n'
            '${jsonEncode([
              0,
              {'type': 'spawn-hybrid-uri', 'url': 'echo_hybrid.dart', 'suitePath': 'test/a_test.dart', 'channel': 1, 'message': 'hi'},
            ])}\n',
          );
          await client.flush();
          final event = await errorMsg.future.timeout(
            const Duration(seconds: 10),
          );
          expect(event['type'], 'error');
          expect(
            (event['error'] as Map)['toString'],
            contains('Build tools do not read stdin'),
          );
          await host.dispose();
          expect(host.activeWorkerCount, 0);
          expect(tempRoot.listSync().whereType<Directory>(), isEmpty);
        });
      },
    );

    test(
      'handles single-write pipelined bad remainder and enforces maxSessions',
      () async {
        final tempRoot = testFolder('hybrid-pipeline-');
        final host = HybridTestHost(
          projectRoot: project,
          dartExecutable: Platform.resolvedExecutable,
          tempRoot: tempRoot,
          maxFrameBytes: 1024,
          maxSessions: 2,
        );
        final server = await _startHostServer(host);

        for (final payload in ['not-json\n', '[0]\n', 'x' * 2048]) {
          final sock = await Socket.connect(
            InternetAddress.loopbackIPv4,
            server.port,
          );
          final done = Completer<void>();
          sock.listen(
            (_) {},
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
            onError: (_) {
              if (!done.isCompleted) done.complete();
            },
          );
          sock.write('$hybridAuthPrefix${host.token}\n$payload');
          await sock.flush();
          await done.future.timeout(const Duration(seconds: 5));
          sock.destroy();
        }

        // Now open 2 live sessions; a 3rd must be dropped cleanly.
        final s1 = await Socket.connect(
          InternetAddress.loopbackIPv4,
          server.port,
        );
        final s2 = await Socket.connect(
          InternetAddress.loopbackIPv4,
          server.port,
        );
        addTearDown(s1.destroy);
        addTearDown(s2.destroy);
        s1.write('$hybridAuthPrefix${host.token}\n');
        s2.write('$hybridAuthPrefix${host.token}\n');
        await Future.wait([s1.flush(), s2.flush()]);
        // Wait for server accept processing with a harmless round-trip via s1/s2.
        final s3 = await Socket.connect(
          InternetAddress.loopbackIPv4,
          server.port,
        );
        final s3Done = Completer<void>();
        s3.listen(
          (_) {},
          onDone: () {
            if (!s3Done.isCompleted) s3Done.complete();
          },
          onError: (_) {
            if (!s3Done.isCompleted) s3Done.complete();
          },
        );
        s3.write('$hybridAuthPrefix${host.token}\n');
        await s3.flush();
        await s3Done.future.timeout(const Duration(seconds: 5));
        s3.destroy();
      },
    );

    test('buffers pre-spawn outbound messages in FIFO order and awaits '
        'in-flight spawn on dispose', () async {
      final tempRoot = testFolder('hybrid-buffer-');
      final host = HybridTestHost(
        projectRoot: project,
        dartExecutable: Platform.resolvedExecutable,
        tempRoot: tempRoot,
      );
      final server = await _startHostServer(host);
      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
      );
      addTearDown(client.destroy);
      final received = <Object?>[];
      final gotAll = Completer<void>();
      client
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            final msg = jsonDecode(line) as List;
            if (msg[0] == 2 && msg.length == 2) {
              final body = msg[1] as Map;
              if (body['type'] == 'data') {
                received.add(body['data']);
                if (received.length == 3 && !gotAll.isCompleted) {
                  gotAll.complete();
                }
              }
            }
          });
      client.write(
        '$hybridAuthPrefix${host.token}\n'
        '${jsonEncode([
          0,
          {'type': 'spawn-hybrid-uri', 'url': 'echo_hybrid.dart', 'suitePath': 'test/a_test.dart', 'channel': 1, 'message': 'first'},
        ])}\n'
        '${jsonEncode([1, 'second'])}\n'
        '${jsonEncode([1, 'third'])}\n',
      );
      await client.flush();
      await gotAll.future.timeout(const Duration(seconds: 10));
      expect(received, ['init:first', 'echo:second', 'echo:third']);
      await host.dispose();

      // Dispose while spawn is in flight must wait until spawned process stops.
      final releaseSpawn = Completer<Process>();
      final spawnStarted = Completer<void>();
      var killed = false;
      final fakeExit = Completer<int>();
      final delayedHost = HybridTestHost(
        projectRoot: project,
        dartExecutable: Platform.resolvedExecutable,
        tempRoot: tempRoot,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) {
              if (!spawnStarted.isCompleted) spawnStarted.complete();
              return releaseSpawn.future;
            },
      );
      final delayedServer = await _startHostServer(delayedHost);
      final delayedClient = await Socket.connect(
        InternetAddress.loopbackIPv4,
        delayedServer.port,
      );
      addTearDown(delayedClient.destroy);
      delayedClient.write(
        '$hybridAuthPrefix${delayedHost.token}\n'
        '${jsonEncode([
          0,
          {'type': 'spawn-hybrid-uri', 'url': 'echo_hybrid.dart', 'suitePath': 'test/a_test.dart', 'channel': 1, 'message': 'wait'},
        ])}\n',
      );
      await delayedClient.flush();
      await spawnStarted.future.timeout(const Duration(seconds: 5));

      var disposeFinished = false;
      final disposeFuture = delayedHost.dispose().then((_) {
        disposeFinished = true;
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(disposeFinished, isFalse);

      releaseSpawn.complete(
        _FakeWorkerProcess(
          fakeExit,
          onKill: () {
            killed = true;
            if (!fakeExit.isCompleted) fakeExit.complete(0);
          },
        ),
      );
      await disposeFuture.timeout(const Duration(seconds: 5));
      expect(killed, isTrue);
      expect(tempRoot.listSync().whereType<Directory>(), isEmpty);
    });

    test(
      'bounds worker stdout lines and handles invalid UTF-8 without deadlock',
      () async {
        final tempRoot = testFolder('hybrid-stdout-');
        _writeFile(project, 'test/bad_utf8_hybrid.dart', '''
import 'dart:io';
import 'package:stream_channel/stream_channel.dart';

void hybridMain(StreamChannel<dynamic> channel, Object? message) {
  stdout.add([0xff, 0xfe, 0x0a]);
  channel.sink.add('after-bad-utf8');
  channel.sink.close();
}
''');
        _writeFile(project, 'test/huge_stdout_hybrid.dart', '''
import 'dart:io';
import 'package:stream_channel/stream_channel.dart';

void hybridMain(StreamChannel<dynamic> channel, Object? message) {
  stdout.write('x' * 4096);
  stdout.write('\\n');
}
''');
        final host = HybridTestHost(
          projectRoot: project,
          dartExecutable: Platform.resolvedExecutable,
          tempRoot: tempRoot,
          maxFrameBytes: 1024,
        );
        final server = await _startHostServer(host);
        final client = await Socket.connect(
          InternetAddress.loopbackIPv4,
          server.port,
        );
        addTearDown(client.destroy);
        final badUtf8Data = Completer<Object?>();
        final hugeError = Completer<Map<String, Object?>>();
        client
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
              final msg = jsonDecode(line) as List;
              if (msg[0] == 2 && msg.length == 2) {
                final body = msg[1] as Map;
                if (body['type'] == 'data' && !badUtf8Data.isCompleted) {
                  badUtf8Data.complete(body['data']);
                }
              } else if (msg[0] == 4 && msg.length == 2) {
                final body = msg[1] as Map;
                if (body['type'] == 'error' && !hugeError.isCompleted) {
                  hugeError.complete(body.cast<String, Object?>());
                }
              }
            });
        client.write(
          '$hybridAuthPrefix${host.token}\n'
          '${jsonEncode([
            0,
            {'type': 'spawn-hybrid-uri', 'url': 'bad_utf8_hybrid.dart', 'suitePath': 'test/a_test.dart', 'channel': 1},
          ])}\n'
          '${jsonEncode([
            0,
            {'type': 'spawn-hybrid-uri', 'url': 'huge_stdout_hybrid.dart', 'suitePath': 'test/a_test.dart', 'channel': 3},
          ])}\n',
        );
        await client.flush();
        expect(
          await badUtf8Data.future.timeout(const Duration(seconds: 10)),
          'after-bad-utf8',
        );
        final errEvent = await hugeError.future.timeout(
          const Duration(seconds: 10),
        );
        expect(
          (errEvent['error'] as Map)['toString'],
          contains('exceeded 1024 bytes'),
        );
        await host.dispose();
      },
    );

    test('supports quotes and dollar signs in worker path and passes message to '
        'optional second hybridMain parameter', () async {
      final tempRoot = testFolder('hybrid-path-opt-');
      final specialName = "o'connor_\$helper.dart";
      _writeFile(project, 'test/$specialName', '''
import 'package:stream_channel/stream_channel.dart';

void hybridMain(StreamChannel<dynamic> channel, [Object? message]) {
  channel.sink.add('opt:\$message');
  channel.sink.close();
}
''');
      final host = HybridTestHost(
        projectRoot: project,
        dartExecutable: Platform.resolvedExecutable,
        tempRoot: tempRoot,
      );
      final server = await _startHostServer(host);
      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
      );
      addTearDown(client.destroy);
      final dataCompleter = Completer<Object?>();
      client
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            final msg = jsonDecode(line) as List;
            if (msg[0] == 2 && msg.length == 2) {
              final body = msg[1] as Map;
              if (body['type'] == 'data' && !dataCompleter.isCompleted) {
                dataCompleter.complete(body['data']);
              }
            }
          });
      client.write(
        '$hybridAuthPrefix${host.token}\n'
        '${jsonEncode([
          0,
          {'type': 'spawn-hybrid-uri', 'url': Uri(path: specialName).toString(), 'suitePath': 'test/a_test.dart', 'channel': 1, 'message': 'payload'},
        ])}\n',
      );
      await client.flush();
      expect(
        await dataCompleter.future.timeout(const Duration(seconds: 10)),
        'opt:payload',
      );
      await host.dispose();
    });

    test('stayAlive: false tears down before second test while stayAlive: true '
        'remains active', () async {
      final tempRoot = testFolder('hybrid-stay-compare-');
      final pidFalse = p.join(tempRoot.path, 'false.pid');
      final pidTrue = p.join(tempRoot.path, 'true.pid');
      final syncServer = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(syncServer.close);
      final host = HybridTestHost(
        projectRoot: project,
        dartExecutable: Platform.resolvedExecutable,
        tempRoot: tempRoot,
      );
      final server = await _startHostServer(host);
      int? workersDuringSecondTest;
      final syncSub = syncServer.listen((sock) async {
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (host.activeWorkerCount == 2 &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        workersDuringSecondTest = host.activeWorkerCount;
        sock.write('go\n');
        await sock.flush();
        await sock.close();
      });
      addTearDown(syncSub.cancel);

      _writeFile(project, 'test/hybrid_stay_test.dart', '''
import 'dart:async';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test('spawns stayAlive false and true', () async {
    final c1 = spawnHybridUri(
      'stay_hybrid.dart',
      message: ${jsonEncode(pidFalse)},
      stayAlive: false,
    );
    expect(await c1.stream.first, 'alive');

    final c2 = spawnHybridUri(
      'stay_hybrid.dart',
      message: ${jsonEncode(pidTrue)},
      stayAlive: true,
    );
    expect(await c2.stream.first, 'alive');
  });

  test('second test runs after stayAlive false teardown', () async {
    final sock = await Socket.connect('127.0.0.1', ${syncServer.port});
    await sock.first;
    sock.destroy();
  });
}
''');
      final entry = writeTestEntrypoint(
        project: project,
        testFiles: [p.join(project, 'test', 'hybrid_stay_test.dart')],
        config: const TestEntrypointConfig(enableHybrid: true),
      );
      final proc = await Process.start(Platform.resolvedExecutable, [
        'run',
        entry.path,
        '--dartbrew-hybrid=127.0.0.1:${server.port}:${host.token}',
      ], workingDirectory: project);
      final stdoutBuf = StringBuffer();
      final stderrBuf = StringBuffer();
      proc.stdout.transform(utf8.decoder).listen(stdoutBuf.write);
      proc.stderr.transform(utf8.decoder).listen(stderrBuf.write);
      final exit = await proc.exitCode.timeout(const Duration(seconds: 25));
      expect(exit, 0, reason: '$stdoutBuf\n$stderrBuf');
      expect(File(pidFalse).existsSync(), isTrue);
      expect(File(pidTrue).existsSync(), isTrue);
      expect(workersDuringSecondTest, 1);
      await host.dispose();
      expect(host.activeWorkerCount, 0);
    });
  });
}

final class _FakeWorkerProcess implements Process {
  final Completer<int> _exit;
  final void Function() onKill;
  final _stdout = StreamController<List<int>>();
  final _stderr = StreamController<List<int>>();
  late final IOSink _stdin = IOSink(_NullConsumer());

  _FakeWorkerProcess(this._exit, {required this.onKill});

  @override
  Future<int> get exitCode => _exit.future;

  @override
  int get pid => 12345;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  IOSink get stdin => _stdin;

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    onKill();
    unawaited(_stdout.close());
    unawaited(_stderr.close());
    return true;
  }
}

final class _NullConsumer implements StreamConsumer<List<int>> {
  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();

  @override
  Future<void> close() async {}
}

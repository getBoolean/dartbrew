import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/src/device/tls_session.dart';
import 'package:dartbrew/src/errors.dart';
import 'package:dartbrew/src/hot_reload/devtools_session.dart';
import 'package:dartbrew/src/hot_reload/vm_service_uri.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/fake_sdk.dart';
import '../support/test_folder.dart';

final class _FakeDevToolsProcess implements Process {
  final List<String> args;
  final _stdout = StreamController<List<int>>();
  final _stderr = StreamController<List<int>>();
  final _exit = Completer<int>();
  final signals = <ProcessSignal>[];

  _FakeDevToolsProcess(this.args);

  void emitStderr(String line) => _stderr.add(utf8.encode('$line\n'));
  void emitStdout(String line) => _stdout.add(utf8.encode('$line\n'));

  void finish([int code = 0]) {
    if (!_exit.isCompleted) {
      unawaited(_stdout.close());
      unawaited(_stderr.close());
      _exit.complete(code);
    }
  }

  void finishWithError(Object error) {
    if (!_exit.isCompleted) {
      unawaited(_stdout.close());
      unawaited(_stderr.close());
      _exit.completeError(error);
    }
  }

  @override
  int get pid => 12345;
  @override
  Stream<List<int>> get stdout => _stdout.stream;
  @override
  Stream<List<int>> get stderr => _stderr.stream;
  @override
  IOSink get stdin => throw UnsupportedError('unused');
  @override
  Future<int> get exitCode => _exit.future;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    finish(0);
    return true;
  }
}

void main() {
  test('passes VM Service URI positionally, guards duplicate start, restarts '
      'on new URI, and redacts auth tokens from stderr', () async {
    final sdkData = fakeSdk(tools: {'dart': 0});
    final sdk = await NativeSdk.load(sdkData.root.path, quick: true);
    final spawned = <_FakeDevToolsProcess>[];
    final stderrLines = <String>[];
    final stderrReceived = Completer<void>();
    final session = DevToolsSession(
      gracePeriod: const Duration(milliseconds: 50),
      start:
          (
            exe,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async {
            final proc = _FakeDevToolsProcess(args);
            spawned.add(proc);
            return proc;
          },
    );
    addTearDown(session.dispose);

    final uri1 = VmServiceUri.parse('http://127.0.0.1:8181/secretOne123/');
    final uri2 = VmServiceUri.parse('http://127.0.0.1:8182/secretTwo456/');

    final started1 = await session.start(
      sdk: sdk,
      vmServiceUri: uri1,
      host: '127.0.0.1',
      port: 9100,
      launchBrowser: false,
      machine: true,
      dtdUri: 'ws://127.0.0.1:9200/dtd',
      onStderr: (line) {
        stderrLines.add(line);
        if (!stderrReceived.isCompleted) stderrReceived.complete();
      },
    );
    expect(started1, isTrue);
    expect(session.isRunning, isTrue);
    expect(spawned, hasLength(1));
    expect(spawned.single.args, [
      'devtools',
      '--host',
      '127.0.0.1',
      '--port',
      '9100',
      '--no-launch-browser',
      '--machine',
      '--dtd-uri',
      'ws://127.0.0.1:9200/dtd',
      'http://127.0.0.1:8181/secretOne123/',
    ]);
    expect(spawned.single.args, isNot(contains('--uri')));

    // Duplicate start for same live URI is a no-op.
    final startedDup = await session.start(sdk: sdk, vmServiceUri: uri1);
    expect(startedDup, isFalse);
    expect(spawned, hasLength(1));

    // Auth token is redacted on stderr.
    spawned.single.emitStderr('Failed connecting to ${uri1.displayHttpUri}');
    await stderrReceived.future.timeout(const Duration(seconds: 2));
    expect(stderrLines.single, isNot(contains('secretOne123')));
    expect(stderrLines.single, contains('<redacted>'));

    // New URI stops prior instance and starts replacement.
    final started2 = await session.start(sdk: sdk, vmServiceUri: uri2);
    expect(started2, isTrue);
    expect(spawned, hasLength(2));
    expect(spawned.first.signals, [ProcessSignal.sigterm]);
    expect(session.activeUri?.displayHttpUri, uri2.displayHttpUri);

    // Zero-URI home-screen launch stops previous URI-bound process.
    final startedHome = await session.start(sdk: sdk);
    expect(startedHome, isTrue);
    expect(spawned, hasLength(3));
    expect(spawned.last.args, ['devtools']);
    expect(session.activeUri, isNull);

    // Crash allows clean restart with same arguments.
    spawned.last.finish(1);
    await session.waitForExit();
    expect(session.isRunning, isFalse);
    final restarted = await session.start(sdk: sdk);
    expect(restarted, isTrue);
    expect(spawned, hasLength(4));
  });

  test(
    'redacts auth token when process launch throws ProcessException',
    () async {
      final sdkData = fakeSdk(tools: {'dart': 0});
      final sdk = await NativeSdk.load(sdkData.root.path, quick: true);
      final uri = VmServiceUri.parse('http://127.0.0.1:8181/topSecretToken/');
      final session = DevToolsSession(
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async => throw ProcessException(
              exe,
              args,
              'cannot reach ${uri.displayHttpUri}',
              2,
            ),
      );
      addTearDown(session.dispose);

      await expectLater(
        session.start(sdk: sdk, vmServiceUri: uri),
        throwsA(
          isA<ProcessException>()
              .having(
                (e) => e.message,
                'message',
                isNot(contains('topSecretToken')),
              )
              .having(
                (e) => e.arguments.join(' '),
                'arguments',
                isNot(contains('topSecretToken')),
              ),
        ),
      );
    },
  );

  test(
    'waitForExit drains stdout and stderr written immediately before exit(1)',
    () async {
      final dir = testFolder('devtools-drain-');
      final script = File(p.join(dir.path, 'emit_and_exit.dart'))
        ..writeAsStringSync('''
import 'dart:io';

void main(List<String> args) {
  for (var i = 0; i < 40; i++) {
    stdout.writeln('out-line-\$i');
    stderr.writeln('err-line-\$i');
  }
  stdout.writeln('out-final-marker');
  stderr.writeln('err-final-marker');
  exit(1);
}
''');
      final sdkData = fakeSdk(tools: {'dart': 0});
      final sdk = await NativeSdk.load(sdkData.root.path, quick: true);
      final stdoutLines = <String>[];
      final stderrLines = <String>[];
      final session = DevToolsSession(
        start:
            (
              _,
              _, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) => Process.start(
              Platform.resolvedExecutable,
              [script.path],
              workingDirectory: workingDirectory,
              environment: environment,
              mode: mode,
            ),
      );
      addTearDown(session.dispose);

      expect(
        await session.start(
          sdk: sdk,
          onStdout: stdoutLines.add,
          onStderr: stderrLines.add,
        ),
        isTrue,
      );
      expect(await session.waitForExit(), 1);
      expect(stdoutLines, contains('out-final-marker'));
      expect(stderrLines, contains('err-final-marker'));
    },
  );

  test('redacts both vmServiceUri and dtdUri across launch errors, stderr, and '
      'all exitCode error types', () async {
    final sdkData = fakeSdk(tools: {'dart': 0});
    final sdk = await NativeSdk.load(sdkData.root.path, quick: true);
    const vmSecret = 'vmSecretToken999';
    const dtdSecret = 'dtdSecretToken888';
    final vmUri = VmServiceUri.parse('http://127.0.0.1:8181/$vmSecret/');
    final dtdUri = 'wss://127.0.0.1:9200/$dtdSecret/ws';

    // ProcessException on launch
    for (final scheme in ['wss', 'ws']) {
      final dtd = '$scheme://127.0.0.1:9200/$dtdSecret/ws';
      final stderrLines = <String>[];
      late _FakeDevToolsProcess proc;
      final session = DevToolsSession(
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              proc = _FakeDevToolsProcess(args);
              return proc;
            },
      );
      addTearDown(session.dispose);
      await session.start(
        sdk: sdk,
        vmServiceUri: vmUri,
        launchBrowser: false,
        dtdUri: dtd,
        onStderr: stderrLines.add,
      );
      proc.emitStderr(
        'Failed to open browser on windows (dtd=$dtd seg=$dtdSecret)',
      );
      proc.finish(0);
      await session.waitForExit();
      expect(stderrLines.single, contains('Failed to open browser on windows'));
      expect(stderrLines.single, isNot(contains(dtdSecret)));

      final launchFailWithFlag = DevToolsSession(
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async => throw ProcessException(
              exe,
              args,
              'failed vm=${vmUri.displayHttpUri} dtd=$dtd seg=$dtdSecret',
              2,
            ),
      );
      addTearDown(launchFailWithFlag.dispose);
      await expectLater(
        launchFailWithFlag.start(
          sdk: sdk,
          vmServiceUri: vmUri,
          launchBrowser: false,
          dtdUri: dtd,
        ),
        throwsA(
          isA<ProcessException>()
              .having((e) => e.message, 'message', isNot(contains(vmSecret)))
              .having((e) => e.message, 'message', isNot(contains(dtdSecret)))
              .having(
                (e) => e.arguments,
                'arguments',
                contains('--no-launch-browser'),
              )
              .having(
                (e) => e.arguments.join(' '),
                'arguments',
                isNot(contains(vmSecret)),
              )
              .having(
                (e) => e.arguments.join(' '),
                'arguments',
                isNot(contains(dtdSecret)),
              ),
        ),
      );
    }

    // Percent-encoded wss:// token redaction (mixed/lower case and decoded).
    {
      const encodedDtd = 'wss://127.0.0.1:9200/sec%2Fret/ws';
      const lowerUri = 'wss://127.0.0.1:9200/sec%2fret/ws';
      final stderrLines = <String>[];
      late _FakeDevToolsProcess proc;
      final session = DevToolsSession(
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              proc = _FakeDevToolsProcess(args);
              return proc;
            },
      );
      addTearDown(session.dispose);
      await session.start(
        sdk: sdk,
        vmServiceUri: vmUri,
        launchBrowser: false,
        dtdUri: encodedDtd,
        onStderr: stderrLines.add,
      );
      proc.emitStderr(
        'Failed to open browser on windows lower=sec%2fret uri=$lowerUri decoded=sec/ret',
      );
      proc.finishWithError(
        DartbrewException(
          4,
          'fail lower=sec%2fret uri=$lowerUri decoded=sec/ret',
        ),
      );
      Object? caught;
      try {
        await session.waitForExit();
      } catch (error) {
        caught = error;
      }
      expect(caught, isNotNull);
      for (final leaked in ['sec%2fret', 'sec%2Fret', 'sec/ret']) {
        expect('$caught', isNot(contains(leaked)));
        expect(stderrLines.single, isNot(contains(leaked)));
      }
      expect(stderrLines.single, contains('Failed to open browser on windows'));

      final launchFailEncoded = DevToolsSession(
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async => throw ProcessException(
              exe,
              args,
              'lower=sec%2fret uri=$lowerUri decoded=sec/ret',
              2,
            ),
      );
      addTearDown(launchFailEncoded.dispose);
      await expectLater(
        launchFailEncoded.start(
          sdk: sdk,
          vmServiceUri: vmUri,
          launchBrowser: false,
          dtdUri: encodedDtd,
        ),
        throwsA(
          isA<ProcessException>()
              .having(
                (e) => e.arguments,
                'arguments',
                contains('--no-launch-browser'),
              )
              .having((e) => e.message, 'message', isNot(contains('sec%2fret')))
              .having((e) => e.message, 'message', isNot(contains('sec%2Fret')))
              .having((e) => e.message, 'message', isNot(contains('sec/ret'))),
        ),
      );
    }

    // Bare wss://... /ws URI without token preserves ordinary "ws" words.
    {
      const bareWsDtd = 'wss://127.0.0.1:9200/ws';
      final stderrLines = <String>[];
      late _FakeDevToolsProcess proc;
      final session = DevToolsSession(
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              proc = _FakeDevToolsProcess(args);
              return proc;
            },
      );
      addTearDown(session.dispose);
      await session.start(
        sdk: sdk,
        vmServiceUri: vmUri,
        launchBrowser: false,
        dtdUri: bareWsDtd,
        onStderr: stderrLines.add,
      );
      proc.emitStderr('Failed to open browser on windows ($bareWsDtd)');
      proc.finish(0);
      await session.waitForExit();
      expect(stderrLines.single, contains('Failed to open browser on windows'));
      expect(stderrLines.single, isNot(contains(bareWsDtd)));

      final launchFailBare = DevToolsSession(
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async =>
                throw ProcessException(exe, args, 'failed $bareWsDtd', 2),
      );
      addTearDown(launchFailBare.dispose);
      await expectLater(
        launchFailBare.start(
          sdk: sdk,
          vmServiceUri: vmUri,
          launchBrowser: false,
          dtdUri: bareWsDtd,
        ),
        throwsA(
          isA<ProcessException>()
              .having(
                (e) => e.arguments,
                'arguments',
                contains('--no-launch-browser'),
              )
              .having((e) => e.message, 'message', isNot(contains(bareWsDtd))),
        ),
      );
    }

    // ProcessException on launch
    final launchFail = DevToolsSession(
      start:
          (
            exe,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async => throw ProcessException(
            exe,
            args,
            'failed vm=${vmUri.displayHttpUri} dtd=$dtdUri seg=$dtdSecret',
            2,
          ),
    );
    addTearDown(launchFail.dispose);
    await expectLater(
      launchFail.start(sdk: sdk, vmServiceUri: vmUri, dtdUri: dtdUri),
      throwsA(
        isA<ProcessException>()
            .having((e) => e.message, 'message', isNot(contains(vmSecret)))
            .having((e) => e.message, 'message', isNot(contains(dtdSecret)))
            .having(
              (e) => e.arguments.join(' '),
              'arguments',
              isNot(contains(vmSecret)),
            )
            .having(
              (e) => e.arguments.join(' '),
              'arguments',
              isNot(contains(dtdSecret)),
            ),
      ),
    );

    // stderr + every exitCode error type
    final errors = <Object>[
      FormatException('bad vm=$vmSecret dtd=$dtdUri'),
      ProcessException(
        'dart',
        ['--dtd-uri', dtdUri, vmUri.displayHttpUri],
        'crash vm=$vmSecret dtd=$dtdSecret',
        3,
      ),
      DartbrewException(4, 'fail vm=$vmSecret dtd=$dtdUri seg=$dtdSecret'),
      StateError('oops vm=$vmSecret dtd=$dtdUri seg=$dtdSecret'),
    ];
    for (final injected in errors) {
      final stderrLines = <String>[];
      late _FakeDevToolsProcess proc;
      final session = DevToolsSession(
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              proc = _FakeDevToolsProcess(args);
              return proc;
            },
      );
      addTearDown(session.dispose);
      await session.start(
        sdk: sdk,
        vmServiceUri: vmUri,
        dtdUri: dtdUri,
        onStderr: stderrLines.add,
      );
      proc.emitStderr('err vm=$vmSecret dtd=$dtdUri seg=$dtdSecret');
      proc.finishWithError(injected);
      Object? caught;
      try {
        await session.waitForExit();
      } catch (error) {
        caught = error;
      }
      expect(caught, isNotNull, reason: 'expected error for $injected');
      expect('$caught', isNot(contains(vmSecret)), reason: '$injected');
      expect('$caught', isNot(contains(dtdSecret)), reason: '$injected');
      expect(
        stderrLines.join('\n'),
        isNot(contains(vmSecret)),
        reason: '$injected',
      );
      expect(
        stderrLines.join('\n'),
        isNot(contains(dtdSecret)),
        reason: '$injected',
      );
    }
  });

  test('spawns loopback proxy for secure VM Service URIs, passes local URI '
      'to dart devtools, and handles malformed //ws DTD URI redaction', () async {
    final sdkData = fakeSdk(tools: {'dart': 0});
    final sdk = await NativeSdk.load(sdkData.root.path, quick: true);
    final tls = TlsSession.generate();
    final spawned = <_FakeDevToolsProcess>[];
    final stderrLines = <String>[];
    final stderrDone = Completer<void>();
    final session = DevToolsSession(
      gracePeriod: const Duration(milliseconds: 50),
      start:
          (
            exe,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async {
            final proc = _FakeDevToolsProcess(args);
            spawned.add(proc);
            return proc;
          },
    );
    addTearDown(session.dispose);

    const token = 'secureSessionTok';
    final secureUri = VmServiceUri.parse(
      'https://127.0.0.1:8181/$token/',
      tlsFingerprint: tls.fingerprintSha256,
    );
    final started = await session.start(
      sdk: sdk,
      vmServiceUri: secureUri,
      dtdUri: 'ws://127.0.0.1:9200//ws',
      onStderr: (line) {
        stderrLines.add(line);
        if (!stderrDone.isCompleted) stderrDone.complete();
      },
    );
    expect(started, isTrue);
    final positional = spawned.single.args.last;
    expect(positional, startsWith('http://127.0.0.1:'));
    expect(positional, endsWith('/$token/'));
    expect(positional, isNot(equals(secureUri.displayHttpUri)));

    // Malformed //ws DTD URI must not replace empty segments or corrupt text.
    spawned.single.emitStderr('plain status message for $token');
    await stderrDone.future.timeout(const Duration(seconds: 2));
    expect(stderrLines.single, 'plain status message for <redacted>');

    // Rotating only tlsFingerprint restarts DevTools and closes the prior proxy.
    final firstProxyPort = Uri.parse(positional).port;
    final rotatedTls = TlsSession.generate();
    final rotatedUri = VmServiceUri.parse(
      'https://127.0.0.1:8181/$token/',
      tlsFingerprint: rotatedTls.fingerprintSha256,
    );
    final restarted = await session.start(sdk: sdk, vmServiceUri: rotatedUri);
    expect(restarted, isTrue);
    expect(spawned, hasLength(2));
    final secondProxyPort = Uri.parse(spawned.last.args.last).port;
    expect(secondProxyPort, isNot(equals(firstProxyPort)));
    await expectLater(
      Socket.connect(
        InternetAddress.loopbackIPv4,
        firstProxyPort,
        timeout: const Duration(milliseconds: 500),
      ),
      throwsA(isA<SocketException>()),
    );
  });
}

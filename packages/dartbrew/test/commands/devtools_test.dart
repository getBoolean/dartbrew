import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartbrew/src/commands/devtools.dart';
import 'package:dartbrew/src/device/tls_session.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:test/test.dart';

import '../support/fake_sdk.dart';

final class _FakeProcess implements Process {
  final List<String> args;
  final _stdout = StreamController<List<int>>();
  final _stderr = StreamController<List<int>>();
  final _exit = Completer<int>();
  final signals = <ProcessSignal>[];

  _FakeProcess(this.args);

  void emitStdout(String line) => _stdout.add(utf8.encode('$line\n'));
  void emitStderr(String line) => _stderr.add(utf8.encode('$line\n'));

  void finish([int code = 0]) {
    if (!_exit.isCompleted) {
      unawaited(_stdout.close());
      unawaited(_stderr.close());
      _exit.complete(code);
    }
  }

  @override
  int get pid => 4242;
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
  CommandRunner<int> makeRunner({
    required Future<Process> Function(
      String exe,
      List<String> args, {
      String? workingDirectory,
      Map<String, String>? environment,
      ProcessStartMode mode,
    })
    start,
    StringSink? out,
    StringSink? err,
    Stream<ProcessSignal> Function()? interrupts,
    Stream<ProcessSignal> Function()? terminations,
  }) {
    final runner = CommandRunner<int>('dartbrew', 'test');
    addSdkOption(runner.argParser);
    runner.addCommand(
      devtoolsCommand(
        start: start,
        out: out ?? StringBuffer(),
        err: err ?? StringBuffer(),
        interrupts: interrupts,
        terminations: terminations,
      ),
    );
    return runner;
  }

  test(
    'launches DevTools home screen with 0 URI args and forwards flags',
    () async {
      final sdk = fakeSdk(tools: {'dart': 0});
      final spawned = <_FakeProcess>[];
      final out = StringBuffer();
      final err = StringBuffer();
      final runner = makeRunner(
        out: out,
        err: err,
        interrupts: () => const Stream.empty(),
        terminations: () => const Stream.empty(),
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              final proc = _FakeProcess(args);
              spawned.add(proc);
              proc.emitStdout('Serving DevTools at http://127.0.0.1:9100.');
              proc.finish(0);
              return proc;
            },
      );

      final code = await runner.run([
        '--sdk',
        sdk.root.path,
        'devtools',
        '--host',
        '127.0.0.1',
        '--port',
        '9100',
        '--no-launch-browser',
        '--machine',
        '--dtd-uri',
        'ws://127.0.0.1:9200/dtd',
      ]);

      expect(code, 0);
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
      ]);
      expect(
        out.toString(),
        contains('Serving DevTools at http://127.0.0.1:9100.'),
      );
      expect(err.toString(), isEmpty);
    },
  );

  test('passes --uri or positional VM Service URI positionally and redacts '
      'auth token from stderr', () async {
    final sdk = fakeSdk(tools: {'dart': 0});
    const secret = 'secretDevToolsToken123';
    for (final invokeArgs in [
      [
        'devtools',
        '--sdk',
        sdk.root.path,
        '--uri',
        'http://127.0.0.1:8181/$secret/',
      ],
      ['devtools', '--sdk', sdk.root.path, 'ws://127.0.0.1:8181/$secret/ws'],
    ]) {
      final spawned = <_FakeProcess>[];
      final err = StringBuffer();
      final runner = makeRunner(
        err: err,
        interrupts: () => const Stream.empty(),
        terminations: () => const Stream.empty(),
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              final proc = _FakeProcess(args);
              spawned.add(proc);
              proc.emitStderr(
                'error connecting to http://127.0.0.1:8181/$secret/',
              );
              proc.finish(2);
              return proc;
            },
      );

      final code = await runner.run(invokeArgs);
      expect(code, 2);
      expect(spawned.single.args, [
        'devtools',
        'http://127.0.0.1:8181/$secret/',
      ]);
      expect(spawned.single.args, isNot(contains('--uri')));
      expect(err.toString(), isNot(contains(secret)));
      expect(err.toString(), contains('<redacted>'));
    }
  });

  test('rejects conflicting URIs, multiple positionals, invalid URIs without '
      'leaking tokens, and out-of-range ports', () async {
    final sdk = fakeSdk(tools: {'dart': 0});
    var spawned = false;
    final runner = makeRunner(
      interrupts: () => const Stream.empty(),
      terminations: () => const Stream.empty(),
      start:
          (
            exe,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async {
            spawned = true;
            return _FakeProcess(args);
          },
    );

    const secret = 'hiddenTokenValue';
    for (final badArgs in [
      [
        'devtools',
        '--sdk',
        sdk.root.path,
        '--uri',
        'http://127.0.0.1:8181/$secret/',
        'http://127.0.0.1:8182/$secret/',
      ],
      [
        'devtools',
        '--sdk',
        sdk.root.path,
        'http://127.0.0.1:8181/$secret/',
        'http://127.0.0.1:8182/$secret/',
      ],
      ['devtools', '--sdk', sdk.root.path, 'ftp://127.0.0.1:8181/$secret/'],
      ['devtools', '--sdk', sdk.root.path, 'http://127.0.0.1/$secret/'],
      ['devtools', '--sdk', sdk.root.path, '--uri', 'http://127.0.0.1:8181/'],
      ['devtools', '--sdk', sdk.root.path, '--port', '-1'],
      ['devtools', '--sdk', sdk.root.path, '--port', '65536'],
      ['devtools', '--sdk', sdk.root.path, '--port', 'abc'],
      ['devtools', '--sdk', sdk.root.path, '--port', '+80'],
    ]) {
      await expectLater(
        runner.run(badArgs),
        throwsA(
          isA<UsageException>().having(
            (e) => e.message,
            'message',
            isNot(contains(secret)),
          ),
        ),
        reason: '$badArgs',
      );
    }
    expect(spawned, isFalse);
  });

  test('forwards --launch-browser when explicitly set', () async {
    final sdk = fakeSdk(tools: {'dart': 0});
    final spawned = <_FakeProcess>[];
    final runner = makeRunner(
      interrupts: () => const Stream.empty(),
      terminations: () => const Stream.empty(),
      start:
          (
            exe,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async {
            final proc = _FakeProcess(args)..finish(0);
            spawned.add(proc);
            return proc;
          },
    );

    expect(
      await runner.run([
        'devtools',
        '--sdk',
        sdk.root.path,
        '--launch-browser',
      ]),
      0,
    );
    expect(spawned.single.args, ['devtools', '--launch-browser']);
  });

  test('disposes DevTools child on SIGINT and SIGTERM', () async {
    final sdk = fakeSdk(tools: {'dart': 0});
    for (final (signal, expectedExit) in [
      (ProcessSignal.sigint, 130),
      (ProcessSignal.sigterm, 143),
    ]) {
      final signals = StreamController<ProcessSignal>();
      addTearDown(signals.close);
      final started = Completer<void>();
      final spawned = <_FakeProcess>[];
      final runner = makeRunner(
        interrupts: () => signal == ProcessSignal.sigint
            ? signals.stream
            : const Stream.empty(),
        terminations: () => signal == ProcessSignal.sigterm
            ? signals.stream
            : const Stream.empty(),
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              final proc = _FakeProcess(args);
              spawned.add(proc);
              if (!started.isCompleted) started.complete();
              return proc;
            },
      );

      final future = runner.run(['devtools', '--sdk', sdk.root.path]);
      await started.future;
      signals.add(signal);

      expect(await future, expectedExit);
      expect(spawned.single.signals, [ProcessSignal.sigterm]);
    }
  });

  test('validates --dtd-uri without echoing secrets and accepts ws/wss with '
      'explicit ports', () async {
    final sdk = fakeSdk(tools: {'dart': 0});
    const secret = 'hiddenDtdSecret';
    final spawned = <_FakeProcess>[];
    final err = StringBuffer();
    final runner = makeRunner(
      err: err,
      interrupts: () => const Stream.empty(),
      terminations: () => const Stream.empty(),
      start:
          (
            exe,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async {
            final proc = _FakeProcess(args);
            spawned.add(proc);
            proc.emitStderr('dtd failed: wss://127.0.0.1:9200/$secret/ws');
            proc.finish(0);
            return proc;
          },
    );

    for (final badDtd in [
      '',
      'ws://127.0.0.1:9200/$secret withspace',
      'ws://127.0.0.1:9200/$secret\n',
      'http://127.0.0.1:9200/$secret',
      'ws:///$secret',
      'ws://127.0.0.1/$secret',
      'ws://127.0.0.1:0/$secret',
      'ws://127.0.0.1:65536/$secret',
      'ws://127.0.0.1:abc/$secret',
      'ws://user:pass@127.0.0.1:9200/$secret',
    ]) {
      await expectLater(
        runner.run(['devtools', '--sdk', sdk.root.path, '--dtd-uri', badDtd]),
        throwsA(
          isA<UsageException>()
              .having((e) => e.message, 'message', isNot(contains(secret)))
              .having(
                (e) => e.message,
                'message',
                isNot(contains('user:pass')),
              ),
        ),
        reason: 'bad --dtd-uri: "$badDtd"',
      );
    }
    expect(spawned, isEmpty);

    final err1 = StringBuffer();
    final runner1 = makeRunner(
      err: err1,
      interrupts: () => const Stream.empty(),
      terminations: () => const Stream.empty(),
      start:
          (
            exe,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async {
            final proc = _FakeProcess(args);
            spawned.add(proc);
            proc.emitStderr('dtd failed: wss://127.0.0.1:9200/$secret/ws');
            proc.finish(0);
            return proc;
          },
    );
    expect(
      await runner1.run([
        'devtools',
        '--sdk',
        sdk.root.path,
        '--dtd-uri',
        'wss://127.0.0.1:9200/$secret/ws',
      ]),
      0,
    );
    expect(err1.toString(), isNot(contains(secret)));
    expect(err1.toString(), contains('<redacted>'));

    final err2 = StringBuffer();
    final runner2 = makeRunner(
      err: err2,
      interrupts: () => const Stream.empty(),
      terminations: () => const Stream.empty(),
      start:
          (
            exe,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async {
            final proc = _FakeProcess(args);
            spawned.add(proc);
            proc.finish(0);
            return proc;
          },
    );
    expect(
      await runner2.run([
        'devtools',
        '--sdk',
        sdk.root.path,
        '--dtd-uri',
        'ws://[::1]:9200/dtd',
      ]),
      0,
    );
    expect(spawned, hasLength(2));
  });

  test(
    'validates --tls-fingerprint and proxies secure URIs through loopback',
    () async {
      final sdk = fakeSdk(tools: {'dart': 0});
      final pin = TlsSession.generate().fingerprintSha256;
      const secret = 'secureDevToolsTok';
      final spawned = <_FakeProcess>[];
      final runner = makeRunner(
        interrupts: () => const Stream.empty(),
        terminations: () => const Stream.empty(),
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              final proc = _FakeProcess(args)..finish(0);
              spawned.add(proc);
              return proc;
            },
      );

      for (final badArgs in [
        ['devtools', '--sdk', sdk.root.path, '--tls-fingerprint', pin],
        [
          'devtools',
          '--sdk',
          sdk.root.path,
          '--uri',
          'https://127.0.0.1:8181/$secret/',
        ],
        [
          'devtools',
          '--sdk',
          sdk.root.path,
          '--uri',
          'https://127.0.0.1:8181/$secret/',
          '--tls-fingerprint',
          'BAD',
        ],
        [
          'devtools',
          '--sdk',
          sdk.root.path,
          '--uri',
          'http://127.0.0.1:8181/$secret/',
          '--tls-fingerprint',
          pin,
        ],
      ]) {
        await expectLater(
          runner.run(badArgs),
          throwsA(isA<UsageException>()),
          reason: '$badArgs',
        );
      }
      expect(spawned, isEmpty);

      final code = await runner.run([
        'devtools',
        '--sdk',
        sdk.root.path,
        '--uri',
        'https://127.0.0.1:8181/$secret/',
        '--tls-fingerprint',
        pin,
      ]);
      expect(code, 0);
      expect(spawned, hasLength(1));
      final positional = spawned.single.args.last;
      expect(positional, startsWith('http://127.0.0.1:'));
      expect(positional, endsWith('/$secret/'));
    },
  );
}

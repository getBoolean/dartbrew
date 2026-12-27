import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartbrew/src/commands/run.dart';
import 'package:dartbrew/src/errors.dart';
import 'package:dartbrew/src/targets/ctr/azahar_device.dart';
import 'package:dartbrew/src/targets/ctr/console_device.dart';
import 'package:dartbrew/src/device/device.dart';
import 'package:dartbrew/src/device/device_choice.dart';
import 'package:dartbrew/src/device/run_identity.dart';
import 'package:dartbrew/src/device/stream.dart';
import 'package:dartbrew/src/device/verdict.dart';
import 'package:dartbrew/src/targets/ctr/netloader.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/test_folder.dart';

File _stubApp() => File(p.join(testFolder('device-app-').path, 'app.3dsx'));

final class _ObservingSocket implements Socket {
  final Socket _inner;
  final void Function() _onChunkDelivered;

  _ObservingSocket(this._inner, this._onChunkDelivered);

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _inner.listen(
    (chunk) {
      onData?.call(chunk);
      _onChunkDelivered();
    },
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  InternetAddress get remoteAddress => _inner.remoteAddress;
  @override
  int get remotePort => _inner.remotePort;
  @override
  InternetAddress get address => _inner.address;
  @override
  int get port => _inner.port;
  @override
  void write(Object? object) => _inner.write(object);
  @override
  void writeln([Object? object = '']) => _inner.writeln(object);
  @override
  void add(List<int> data) => _inner.add(data);
  @override
  Future<void> flush() => _inner.flush();
  @override
  Future<void> close() => _inner.close();
  @override
  void destroy() => _inner.destroy();
  @override
  Future<void> get done => _inner.done;
  @override
  Never noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation) as Never;
}

final class _ObservingServerSocket implements ServerSocket {
  final ServerSocket _inner;
  final void Function() _onFirstChunkDelivered;
  var _wrappedFirst = false;

  _ObservingServerSocket(this._inner, this._onFirstChunkDelivered);

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _inner.listen(
    (socket) {
      if (!_wrappedFirst) {
        _wrappedFirst = true;
        onData?.call(_ObservingSocket(socket, _onFirstChunkDelivered));
      } else {
        onData?.call(socket);
      }
    },
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  InternetAddress get address => _inner.address;
  @override
  int get port => _inner.port;
  @override
  Future<ServerSocket> close() => _inner.close();
  @override
  Never noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation) as Never;
}

const _identity = RunIdentity(
  schema: 2,
  runId: '0123456789abcdef0123456789abcdef',
  fixture: 'hello',
  mode: BuildMode.jit,
  compatibility: 'ctr-jit-1',
  artifactSha256: 'a',
  buildId: 'b',
  environment: RunEnvironment.hardware,
);

String _record(Map<String, Object?> fields) =>
    'CTR_RUNTIME ${jsonEncode({...fields, 'run_id': _identity.runId})}\n';

/// The records of a passing run of [_identity].
String _passingRun() => [
  _record({
    'event': 'begin',
    'schema': 2,
    'fixture': 'hello',
    'mode': 'jit',
    'compatibility': 'ctr-jit-1',
    'artifact_sha256': 'a',
    'build_id': 'b',
    'environment': 'hardware',
  }),
  _record({'event': 'output', 'text': 'hello'}),
  _record({'event': 'assert', 'name': 'cleanup', 'status': 'pass'}),
  _record({'event': 'terminal', 'outcome': 'pass', 'assertions': 1}),
].join();

final class _FakeDevice implements RunDevice {
  final bool Function(InternetAddress address) accepts;
  final Future<void> Function(int hostPort) onLaunch;
  final void Function()? onDispose;

  _FakeDevice({required this.accepts, required this.onLaunch, this.onDispose});

  @override
  RunEnvironment get environment => RunEnvironment.hardware;

  @override
  bool acceptsPeer(InternetAddress address) => accepts(address);

  @override
  Future<void> launch(File app, RunIdentity identity, int hostPort) =>
      onLaunch(hostPort);

  @override
  Future<void> dispose() async {
    onDispose?.call();
  }
}

final class _FakeJournalingDevice implements JournalingDevice {
  final Future<void> Function(int hostPort) onLaunch;
  final Stream<List<int>> Function() onJournal;

  _FakeJournalingDevice({required this.onLaunch, required this.onJournal});

  @override
  RunEnvironment get environment => RunEnvironment.azahar;

  @override
  bool acceptsPeer(InternetAddress address) => address.isLoopback;

  @override
  Future<void> launch(File app, RunIdentity identity, int hostPort) =>
      onLaunch(hostPort);

  @override
  Stream<List<int>> journal() => onJournal();

  @override
  Future<void> dispose() async {}
}

/// Whether the host closes [socket] within [within].
Future<bool> _closedByHost(Socket socket, Duration within) => socket
    .drain<void>()
    .then((_) => true, onError: (Object _) => true)
    .timeout(within, onTimeout: () => false);

DeviceRunSettings _settings(DeviceChoice device) => DeviceRunSettings(
  mode: BuildMode.jit,
  device: device,
  wait: Duration.zero,
  timeout: null,
  hostPort: defaultHostPort,
  project: '.',
  offline: false,
  sdkPath: '.',
);

void main() {
  group('host listener', () {
    test(
      'keeps the stream failure and refuses a run when the loader does not return',
      () async {
        final listener = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        var disposals = 0;
        final result = await runOnDevice(
          device: _FakeDevice(
            accepts: (_) => true,
            onLaunch: (_) async {},
            onDispose: () {
              disposals++;
              throw const DartbrewException(1, 'Loader did not return');
            },
          ),
          app: _stubApp(),
          identity: _identity,
          listener: listener,
          deadlines: const RunDeadlines(connect: Duration(milliseconds: 10)),
        );
        expect(disposals, 1);
        expect(result.exit.code, 1);
        expect(result.verdict.outcome, Outcome.incomplete);
        expect(result.verdict.reason, contains('never connected back'));
        expect(result.verdict.reason, contains('Loader did not return'));
        expect(result.verdict.reason, isNot(contains('.. ')));
      },
    );
    test(
      'routes dispose errors on launch failure to onCleanupError, not onError',
      () async {
        final listener = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        final programErrors = <String>[];
        final cleanupErrors = <String>[];
        await expectLater(
          runOnDevice(
            device: _FakeDevice(
              accepts: (_) => true,
              onLaunch: (_) async =>
                  throw const DartbrewException(1, 'upload failed'),
              onDispose: () =>
                  throw const DartbrewException(1, 'cleanup failed'),
            ),
            app: _stubApp(),
            identity: _identity,
            listener: listener,
            onError: programErrors.add,
            onCleanupError: cleanupErrors.add,
          ),
          throwsA(
            isA<DartbrewException>().having(
              (e) => e.message,
              'message',
              'upload failed',
            ),
          ),
        );
        expect(programErrors, isEmpty);
        expect(cleanupErrors, ['cleanup failed']);
      },
    );
    test('closes a connection from a peer the device rejects and streams '
        'the expected peer instead', () async {
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(listener.close);
      var peers = 0;
      bool? foreignClosed;
      final device = _FakeDevice(
        // The first peer stands in for a foreign host on the network.
        accepts: (_) => peers++ > 0,
        onLaunch: (port) async {
          final foreign = await Socket.connect(
            InternetAddress.loopbackIPv4,
            port,
          );
          foreignClosed = await _closedByHost(
            foreign,
            const Duration(seconds: 2),
          );
          foreign.destroy();
          final app = await Socket.connect(InternetAddress.loopbackIPv4, port);
          app.write(_passingRun());
          try {
            await app.flush();
            await app.close();
          } on SocketException {
            app.destroy();
          }
        },
      );

      final result = await runOnDevice(
        device: device,
        app: _stubApp(),
        identity: _identity,
        listener: listener,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );

      expect(foreignClosed, isTrue);
      expect(result.verdict.outcome, Outcome.pass);
      expect(result.verdict.output, ['hello']);
    });

    test(
      'forwards input to the app and ends it by closing the host side',
      () async {
        final listener = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        final received = <int>[];
        final device = _FakeDevice(
          accepts: (_) => true,
          onLaunch: (port) async {
            final app = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            // The real runtime sends `begin` before reading stdin, then reads
            // stdin to EOF, then sends cleanup/terminal and closes.
            app.write(
              _record({
                'event': 'begin',
                'schema': 2,
                'fixture': 'hello',
                'mode': 'jit',
                'compatibility': 'ctr-jit-1',
                'artifact_sha256': 'a',
                'build_id': 'b',
                'environment': 'hardware',
              }),
            );
            await app.flush();
            app.listen(
              received.addAll,
              onDone: () async {
                app.write(
                  [
                    _record({'event': 'output', 'text': 'hello'}),
                    _record({
                      'event': 'assert',
                      'name': 'cleanup',
                      'status': 'pass',
                    }),
                    _record({
                      'event': 'terminal',
                      'outcome': 'pass',
                      'assertions': 1,
                    }),
                  ].join(),
                );
                await app.flush();
                await app.close();
              },
            );
          },
        );

        final result = await runOnDevice(
          device: device,
          app: _stubApp(),
          identity: _identity,
          listener: listener,
          input: () => Stream.fromIterable([
            utf8.encode('line one\n'),
            utf8.encode('line two\n'),
          ]),
          deadlines: const RunDeadlines(
            connect: Duration(seconds: 5),
            idle: Duration(seconds: 5),
          ),
        );

        expect(utf8.decode(received), 'line one\nline two\n');
        expect(result.verdict.outcome, Outcome.pass);
      },
    );

    test('stops reading input that never ends when the run ends', () async {
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(listener.close);
      final input = StreamController<List<int>>();
      final device = _FakeDevice(
        accepts: (_) => true,
        onLaunch: (port) async {
          final app = await Socket.connect(InternetAddress.loopbackIPv4, port);
          app.listen((_) {}, onError: (Object _) {});
          app.write(_passingRun());
          await app.flush();
          await app.close();
        },
      );

      final result = await runOnDevice(
        device: device,
        app: _stubApp(),
        identity: _identity,
        listener: listener,
        input: () => input.stream,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );

      expect(result.verdict.outcome, Outcome.pass);
      expect(input.hasListener, isFalse);
    });

    test('a console accepts only its own address', () {
      final device = ConsoleDevice(
        NetloaderClient(),
        InternetAddress('192.168.1.20'),
      );
      expect(device.acceptsPeer(InternetAddress('192.168.1.20')), isTrue);
      expect(device.acceptsPeer(InternetAddress('192.168.1.21')), isFalse);
      expect(device.acceptsPeer(InternetAddress.loopbackIPv4), isFalse);
    });

    test('Azahar accepts only loopback', () {
      final device = AzaharDevice(executable: 'azahar', sdmc: 'sdmc');
      expect(device.acceptsPeer(InternetAddress.loopbackIPv4), isTrue);
      expect(device.acceptsPeer(InternetAddress('192.168.1.20')), isFalse);
    });

    test('binds loopback for Azahar runs and every interface for consoles, '
        'unless an address is given', () {
      final runner = DeviceRunner();
      expect(
        runner.listenAddressFor(_settings(const Azahar(null))),
        InternetAddress.loopbackIPv4,
      );
      expect(
        runner.listenAddressFor(_settings(const DiscoverConsole())),
        InternetAddress.anyIPv4,
      );
      expect(
        runner.listenAddressFor(
          _settings(ConsoleAt(InternetAddress('192.168.1.20'))),
        ),
        InternetAddress.anyIPv4,
      );
      final given = InternetAddress('127.0.0.5');
      expect(
        DeviceRunner(
          listenAddress: given,
        ).listenAddressFor(_settings(const Azahar(null))),
        given,
      );
    });
  });

  group('line length cap', () {
    const cap = RuntimeLineParser.maxLineLength;

    test('a record line of exactly the cap is parsed', () {
      const head = '${RuntimeLineParser.prefix}{"event":"output","text":"';
      const tail = '"}';
      final line = '$head${'x' * (cap - head.length - tail.length)}$tail';
      expect(utf8.encode(line), hasLength(cap));
      final lines = RuntimeLineParser().feed(utf8.encode('$line\n'));
      expect(lines, [isA<RuntimeRecord>()]);
    });

    test('a record line over the cap is one malformed record and its rest '
        'is skipped up to the next line', () {
      final parser = RuntimeLineParser();
      final lines = [
        ...parser.feed(utf8.encode('${RuntimeLineParser.prefix}{"text":"')),
        for (var i = 0; i < 5; i++) ...parser.feed(List.filled(cap ~/ 2, 0x78)),
        ...parser.feed(utf8.encode('"}\n${_record({'event': 'output'})}')),
        ...parser.close(),
      ];
      expect(lines, [isA<MalformedRecord>(), isA<RuntimeRecord>()]);
    });

    test('an unprefixed line over the cap is ignored', () {
      final parser = RuntimeLineParser();
      final lines = [
        ...parser.feed(List.filled(cap + 1, 0x78)),
        ...parser.feed(utf8.encode('\n${_record({'event': 'output'})}')),
      ];
      expect(lines, [isA<RuntimeRecord>()]);
    });

    test('an unfinished line over the cap adds nothing on close', () {
      final parser = RuntimeLineParser();
      final lines = [
        ...parser.feed(utf8.encode(RuntimeLineParser.prefix)),
        ...parser.feed(List.filled(cap, 0x78)),
        ...parser.close(),
      ];
      expect(lines, [isA<MalformedRecord>()]);
    });
  });

  test(
    'runOnDevice handles StateError from an already-listened input stream',
    () async {
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(listener.close);
      final device = _FakeDevice(
        accepts: (_) => true,
        onLaunch: (port) async {
          final app = await Socket.connect(InternetAddress.loopbackIPv4, port);
          app.write(_passingRun());
          await app.flush();
          await app.close();
        },
      );
      final result = await runOnDevice(
        device: device,
        app: _stubApp(),
        identity: _identity,
        listener: listener,
        input: () => throw StateError('Stream has already been listened to.'),
      );
      expect(result.verdict.outcome, Outcome.pass);
      expect(result.exit.code, 0);
    },
  );

  test(
    'an unauthenticated early connection cannot hijack the run or steal stdin',
    () async {
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(listener.close);
      final rogueDelivered = Completer<void>();
      final observed = _ObservingServerSocket(listener, () {
        if (!rogueDelivered.isCompleted) rogueDelivered.complete();
      });
      final rogueReceived = <int>[];
      final appReceived = <int>[];
      Socket? rogue;
      final device = _FakeDevice(
        accepts: (_) => true,
        onLaunch: (port) async {
          rogue = await Socket.connect(InternetAddress.loopbackIPv4, port);
          rogue!.listen(rogueReceived.addAll, onError: (Object _) {});
          rogue!.write(
            'CTR_RUNTIME {"event":"output","run_id":"wrong","text":"x"}\n',
          );
          await rogue!.flush();
          await rogueDelivered.future.timeout(const Duration(seconds: 5));

          final app = await Socket.connect(InternetAddress.loopbackIPv4, port);
          app.write(
            _record({
              'event': 'begin',
              'schema': 2,
              'fixture': 'hello',
              'mode': 'jit',
              'compatibility': 'ctr-jit-1',
              'artifact_sha256': 'a',
              'build_id': 'b',
              'environment': 'hardware',
            }),
          );
          await app.flush();
          app.listen(
            appReceived.addAll,
            onDone: () async {
              app.write(
                [
                  _record({'event': 'output', 'text': 'hello'}),
                  _record({
                    'event': 'assert',
                    'name': 'cleanup',
                    'status': 'pass',
                  }),
                  _record({
                    'event': 'terminal',
                    'outcome': 'pass',
                    'assertions': 1,
                  }),
                ].join(),
              );
              await app.flush();
              await app.close();
            },
          );
        },
      );

      final result = await runOnDevice(
        device: device,
        app: _stubApp(),
        identity: _identity,
        listener: observed,
        input: () => Stream.fromIterable([utf8.encode('secret-stdin\n')]),
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );
      rogue?.destroy();

      expect(rogueReceived, isEmpty);
      expect(utf8.decode(appReceived), 'secret-stdin\n');
      expect(result.verdict.outcome, Outcome.pass);
    },
  );

  test(
    'silent unauthenticated connections past the pending cap do not block the '
    'real app',
    () async {
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(listener.close);
      final rogues = <Socket>[];
      final evicted = Completer<void>();
      final device = _FakeDevice(
        accepts: (_) => true,
        onLaunch: (port) async {
          for (var i = 0; i < 10; i++) {
            final rogue = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            rogue.listen(
              (_) {},
              onDone: () {
                if (i < 2 && !evicted.isCompleted) evicted.complete();
              },
              onError: (Object _) {},
            );
            rogues.add(rogue);
          }
          await evicted.future.timeout(const Duration(seconds: 5));
          final app = await Socket.connect(InternetAddress.loopbackIPv4, port);
          app.write(_passingRun());
          await app.flush();
          await app.close();
        },
      );

      final result = await runOnDevice(
        device: device,
        app: _stubApp(),
        identity: _identity,
        listener: listener,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );
      for (final rogue in rogues) {
        rogue.destroy();
      }
      expect(result.verdict.outcome, Outcome.pass);
      expect(result.verdict.output, ['hello']);
    },
  );

  group('journal failover', () {
    final beginRecord = _record({
      'event': 'begin',
      'schema': 2,
      'fixture': 'hello',
      'mode': 'jit',
      'compatibility': 'ctr-jit-1',
      'artifact_sha256': 'a',
      'build_id': 'b',
      'environment': 'hardware',
    });
    final outputRecord = _record({'event': 'output', 'text': 'hello'});
    final cleanupRecord = _record({
      'event': 'assert',
      'name': 'cleanup',
      'status': 'pass',
    });
    final terminalRecord = _record({
      'event': 'terminal',
      'outcome': 'pass',
      'assertions': 1,
    });

    test(
      'continues from the journal after matching delivered prefix',
      () async {
        final listener = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        final outputs = <String>[];
        final device = _FakeJournalingDevice(
          onLaunch: (port) async {
            final app = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            app.write(beginRecord + outputRecord);
            await app.flush();
            await app.close();
          },
          onJournal: () => Stream.fromIterable([
            utf8.encode(
              'CTR_RUNTIME {"event":"output","run_id":"old","text":"stale"}\n'
              '$beginRecord$outputRecord$cleanupRecord$terminalRecord',
            ),
          ]),
        );

        final result = await runOnDevice(
          device: device,
          app: _stubApp(),
          identity: _identity,
          listener: listener,
          onOutput: outputs.add,
          deadlines: const RunDeadlines(
            connect: Duration(seconds: 5),
            idle: Duration(seconds: 5),
          ),
        );

        expect(result.verdict.outcome, Outcome.pass);
        expect(result.verdict.cleanup, 'pass');
        expect(outputs, ['hello']);
      },
    );

    test('rejects journal failover when prefix digest mismatches', () async {
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(listener.close);
      final outputs = <String>[];
      final tampered = _record({'event': 'output', 'text': 'tampered'});
      final device = _FakeJournalingDevice(
        onLaunch: (port) async {
          final app = await Socket.connect(InternetAddress.loopbackIPv4, port);
          app.write(beginRecord + outputRecord);
          await app.flush();
          await app.close();
        },
        onJournal: () => Stream.fromIterable([
          utf8.encode('$beginRecord$tampered$cleanupRecord$terminalRecord'),
        ]),
      );

      final result = await runOnDevice(
        device: device,
        app: _stubApp(),
        identity: _identity,
        listener: listener,
        onOutput: outputs.add,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );

      expect(result.verdict.outcome, Outcome.incomplete);
      expect(result.streamEnd, StreamEnd.closed);
      expect(outputs, ['hello']);
    });
  });

  group('begin authentication and fast fail', () {
    test(
      'non-begin record with matching run_id cannot hijack pending slot',
      () async {
        final listener = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        final rogueDelivered = Completer<void>();
        final observed = _ObservingServerSocket(listener, () {
          if (!rogueDelivered.isCompleted) rogueDelivered.complete();
        });
        final device = _FakeDevice(
          accepts: (_) => true,
          onLaunch: (port) async {
            final rogue = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            rogue.write(_record({'event': 'output', 'text': 'spoofed'}));
            await rogue.flush();
            await rogueDelivered.future.timeout(const Duration(seconds: 5));

            final app = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            app.write(_passingRun());
            await app.flush();
            await app.close();
            rogue.destroy();
          },
        );
        final result = await runOnDevice(
          device: device,
          app: _stubApp(),
          identity: _identity,
          listener: observed,
          deadlines: const RunDeadlines(
            connect: Duration(seconds: 5),
            idle: Duration(seconds: 5),
          ),
        );
        expect(result.verdict.outcome, Outcome.pass);
        expect(result.verdict.output, ['hello']);
      },
    );

    test(
      'fails fast when an accepted connection violates the protocol',
      () async {
        final listener = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        Socket? openApp;
        addTearDown(() => openApp?.destroy());
        final watch = Stopwatch()..start();
        final device = _FakeDevice(
          accepts: (_) => true,
          onLaunch: (port) async {
            openApp = await Socket.connect(InternetAddress.loopbackIPv4, port);
            openApp!.write(
              _record({
                'event': 'begin',
                'schema': 2,
                'fixture': 'hello',
                'mode': 'jit',
                'compatibility': 'ctr-jit-1',
                'artifact_sha256': 'a',
                'build_id': 'b',
                'environment': 'hardware',
              }),
            );
            openApp!.write(_record({'event': 'bogus'}));
            await openApp!.flush();
          },
        );
        final result = await runOnDevice(
          device: device,
          app: _stubApp(),
          identity: _identity,
          listener: listener,
          deadlines: const RunDeadlines(
            connect: Duration(seconds: 5),
            idle: Duration(seconds: 5),
          ),
        );
        expect(result.verdict.outcome, Outcome.incomplete);
        expect(result.verdict.reason, 'unknown event');
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      },
    );
  });
}

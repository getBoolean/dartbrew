import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartbrew/src/commands/run.dart';
import 'package:dartbrew/src/errors.dart';
import 'package:dartbrew/src/hot_reload/vm_service_uri.dart';
import 'package:dartbrew/src/targets/ctr/azahar_device.dart';
import 'package:dartbrew/src/targets/ctr/console_device.dart';
import 'package:dartbrew/src/device/device.dart';
import 'package:dartbrew/src/device/device_choice.dart';
import 'package:dartbrew/src/device/run_identity.dart';
import 'package:dartbrew/src/device/stream.dart';
import 'package:dartbrew/src/device/tls_session.dart';
import 'package:dartbrew/src/device/transport.dart';
import 'package:dartbrew/src/device/verdict.dart';
import 'package:dartbrew/src/targets/ctr/netloader.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/test_folder.dart';

File _stubApp() => File(p.join(testFolder('device-app-').path, 'app.3dsx'));

final class _ObservingRawSocket implements RawSocket {
  final RawSocket _inner;
  final void Function() _onChunkDelivered;

  _ObservingRawSocket(this._inner, this._onChunkDelivered);

  @override
  StreamSubscription<RawSocketEvent> listen(
    void Function(RawSocketEvent event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _inner.listen(
    (event) {
      onData?.call(event);
      if (event == RawSocketEvent.read) {
        _onChunkDelivered();
      }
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
  bool get readEventsEnabled => _inner.readEventsEnabled;
  @override
  set readEventsEnabled(bool value) => _inner.readEventsEnabled = value;
  @override
  bool get writeEventsEnabled => _inner.writeEventsEnabled;
  @override
  set writeEventsEnabled(bool value) => _inner.writeEventsEnabled = value;
  @override
  int available() => _inner.available();
  @override
  Uint8List? read([int? len]) => _inner.read(len);
  @override
  int write(List<int> buffer, [int offset = 0, int? count]) =>
      _inner.write(buffer, offset, count);
  @override
  void shutdown(SocketDirection direction) => _inner.shutdown(direction);
  @override
  Future<RawSocket> close() => _inner.close();
  @override
  Never noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation) as Never;
}

final class _ObservingServerSocket implements RawServerSocket {
  final RawServerSocket _inner;
  final void Function() _onFirstChunkDelivered;
  var _wrappedFirst = false;

  _ObservingServerSocket(this._inner, this._onFirstChunkDelivered);

  @override
  StreamSubscription<RawSocket> listen(
    void Function(RawSocket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _inner.listen(
    (socket) {
      if (!_wrappedFirst) {
        _wrappedFirst = true;
        onData?.call(_ObservingRawSocket(socket, _onFirstChunkDelivered));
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
  Future<RawServerSocket> close() => _inner.close();
  @override
  Never noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation) as Never;
}

final _identity = RunIdentity(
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
        final listener = await RawServerSocket.bind(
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
        expect(result.returnConfirmed, isFalse);
        expect(result.cleanupError, 'Loader did not return');
        expect(result.verdict.outcome, Outcome.incomplete);
        expect(result.verdict.reason, contains('never connected back'));
        expect(result.verdict.reason, contains('Loader did not return'));
        expect(result.verdict.reason, isNot(contains('.. ')));
      },
    );
    test(
      'routes dispose errors on launch failure to onCleanupError, not onError',
      () async {
        final listener = await RawServerSocket.bind(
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
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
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
      expect(result.returnConfirmed, isTrue);
      expect(result.cleanupError, isNull);
      expect(result.verdict.outcome, Outcome.pass);
      expect(result.verdict.output, ['hello']);
    });

    test(
      'forwards input to the app and ends it by closing the host side',
      () async {
        final listener = await RawServerSocket.bind(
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
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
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
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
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
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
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
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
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
        final listener = await RawServerSocket.bind(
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
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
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

    test(
      'excludes vm_service and isolate_state from delivered journal prefix',
      () async {
        final listener = await RawServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        final outputs = <String>[];
        final vmServices = <VmServiceUri>[];
        final states = <IsolateLifecycleState>[];
        final vmRecord = _record({
          'event': 'vm_service',
          'uri': 'http://127.0.0.1:8181/tok/',
        });
        final stateRecord = _record({
          'event': 'isolate_state',
          'state': 'running',
        });
        final device = _FakeJournalingDevice(
          onLaunch: (port) async {
            final app = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            app.write(beginRecord + vmRecord + stateRecord + outputRecord);
            await app.flush();
            await app.close();
          },
          onJournal: () => Stream.fromIterable([
            utf8.encode(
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
          onVmService: vmServices.add,
          onIsolateState: states.add,
          deadlines: const RunDeadlines(
            connect: Duration(seconds: 5),
            idle: Duration(seconds: 5),
          ),
        );

        expect(result.verdict.outcome, Outcome.pass);
        expect(outputs, ['hello']);
        expect(vmServices.map((uri) => uri.displayHttpUri), [
          'http://127.0.0.1:8181/tok/',
        ]);
        expect(
          vmServices.single.httpUri,
          Uri.parse('http://127.0.0.1:8181/tok/'),
        );
        expect(states, [IsolateLifecycleState.running]);
      },
    );
  });

  group('vm_service URI validation', () {
    test('accepts explicit port 80 and preserves displayHttpUri', () async {
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(listener.close);
      final received = <VmServiceUri>[];
      final device = _FakeDevice(
        accepts: (addr) => addr.isLoopback,
        onLaunch: (port) async {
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
          app.write(
            _record({'event': 'vm_service', 'uri': 'http://127.0.0.1:80/tok/'}),
          );
          app.write(
            _record({'event': 'assert', 'name': 'cleanup', 'status': 'pass'}),
          );
          app.write(
            _record({
              'event': 'terminal',
              'outcome': 'pass',
              'assertions': 1,
              'exit_code': 0,
            }),
          );
          await app.flush();
          await app.close();
        },
      );

      final result = await runOnDevice(
        device: device,
        app: _stubApp(),
        identity: _identity,
        listener: listener,
        onVmService: received.add,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );

      expect(result.verdict.outcome, Outcome.pass);
      expect(received, hasLength(1));
      expect(received.single.port, 80);
      expect(received.single.displayHttpUri, 'http://127.0.0.1:80/tok/');
    });

    for (final invalid in [
      'ws://127.0.0.1:8181/tok/',
      'http://192.0.2.99:8181/tok/',
      'http://localhost:8181/tok/',
      'http://127.0.0.1/tok/',
      'http://127.0.0.1:0/tok/',
      'http://127.0.0.1:8181/',
      'http://user:pass@127.0.0.1:8181/tok/',
      'http://@127.0.0.1:8181/tok/',
      'http://127.0.0.1:8181/./',
      'http://127.0.0.1:8181/%2e/',
      'http://127.0.0.1:8181/tok%0d%0a/',
      'http://127.0.0.1:8181/tok/?a=1',
      'http://127.0.0.1:8181/tok/?',
      'http://127.0.0.1:8181/tok/#frag',
      'http://127.0.0.1:8181/tok/#',
    ]) {
      test('rejects invalid vm_service uri $invalid', () async {
        final listener = await RawServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        final received = <VmServiceUri>[];
        final device = _FakeDevice(
          accepts: (addr) => addr.isLoopback,
          onLaunch: (port) async {
            final app = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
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
            app.write(_record({'event': 'vm_service', 'uri': invalid}));
            await app.flush();
            await app.close();
          },
        );

        final result = await runOnDevice(
          device: device,
          app: _stubApp(),
          identity: _identity,
          listener: listener,
          onVmService: received.add,
          deadlines: const RunDeadlines(
            connect: Duration(seconds: 5),
            idle: Duration(seconds: 5),
          ),
        );

        expect(received, isEmpty);
        expect(result.verdict.outcome, Outcome.incomplete);
        expect(result.verdict.reason, 'invalid vm_service uri');
      });
    }
  });

  group('begin authentication and fast fail', () {
    test(
      'non-begin record with matching run_id cannot hijack pending slot',
      () async {
        final listener = await RawServerSocket.bind(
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
        final listener = await RawServerSocket.bind(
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

  group('dispose, peer limits, journal errors, and discovery', () {
    test(
      'runOnDevice downgrades pass to incomplete / exit 1 when dispose fails',
      () async {
        final listener = await RawServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        final result = await runOnDevice(
          device: _FakeDevice(
            accepts: (_) => true,
            onLaunch: (port) async {
              final app = await Socket.connect(
                InternetAddress.loopbackIPv4,
                port,
              );
              app.write(_passingRun());
              await app.flush();
              await app.close();
            },
            onDispose: () => throw const DartbrewException(1, 'return failed'),
          ),
          app: _stubApp(),
          identity: _identity,
          listener: listener,
          deadlines: const RunDeadlines(
            connect: Duration(seconds: 5),
            idle: Duration(seconds: 5),
          ),
        );
        expect(result.verdict.outcome, Outcome.incomplete);
        expect(result.exit.code, 1);
        expect(result.verdict.reason, contains('return failed'));
      },
    );

    test(
      'ConsoleDevice.dispose does not call waitForReturn after failed launch',
      () async {
        final calls = <String>[];
        final transport = _FakeReturningTransport(calls, failUpload: true);
        final device = ConsoleDevice(transport, InternetAddress.loopbackIPv4);
        await expectLater(
          device.launch(_stubApp(), _identity, 17491),
          throwsA(isA<DartbrewException>()),
        );
        await device.dispose();
        expect(calls, ['upload']);
      },
    );

    test('rejects a second TCP peer after first peer promotion', () async {
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(listener.close);
      bool? secondClosed;
      final promoted = Completer<void>();
      final appDone = Completer<void>();
      final device = _FakeDevice(
        accepts: (_) => true,
        onLaunch: (port) async {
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
                }) +
                _record({'event': 'output', 'text': 'ready'}),
          );
          await app.flush();
          await promoted.future.timeout(const Duration(seconds: 5));
          final second = await Socket.connect(
            InternetAddress.loopbackIPv4,
            port,
          );
          secondClosed = await _closedByHost(
            second,
            const Duration(seconds: 2),
          );
          second.destroy();
          app.write(
            _record({'event': 'output', 'text': 'hello'}) +
                _record({
                  'event': 'assert',
                  'name': 'cleanup',
                  'status': 'pass',
                }) +
                _record({
                  'event': 'terminal',
                  'outcome': 'pass',
                  'assertions': 1,
                }),
          );
          await app.flush();
          await app.close();
          appDone.complete();
        },
      );
      final result = await runOnDevice(
        device: device,
        app: _stubApp(),
        identity: _identity,
        listener: listener,
        onOutput: (_) {
          if (!promoted.isCompleted) promoted.complete();
        },
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );
      await appDone.future;
      expect(secondClosed, isTrue);
      expect(result.verdict.outcome, Outcome.pass);
    });

    test('evicts unauthenticated peer exceeding maxPreAuthBytes', () async {
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(listener.close);
      final peerClosed = Completer<bool>();
      final device = _FakeDevice(
        accepts: (_) => true,
        onLaunch: (port) async {
          final flood = await Socket.connect(
            InternetAddress.loopbackIPv4,
            port,
          );
          flood.listen(
            (_) {},
            onDone: () {
              if (!peerClosed.isCompleted) peerClosed.complete(true);
            },
            onError: (_) {
              if (!peerClosed.isCompleted) peerClosed.complete(true);
            },
          );
          flood.add(List.filled(RuntimeLineParser.maxLineLength + 1024, 0x41));
          try {
            await flood.flush();
          } on SocketException {
            // Host may have already destroyed the socket.
          }
          await peerClosed.future.timeout(const Duration(seconds: 5));
          flood.destroy();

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
      expect(await peerClosed.future, isTrue);
      expect(result.verdict.outcome, Outcome.pass);
    });

    test('drops silent unauthenticated peer when preAuthTimer expires', () async {
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(listener.close);
      final peerClosed = Completer<bool>();
      final device = _FakeDevice(
        accepts: (_) => true,
        onLaunch: (port) async {
          final silent = await Socket.connect(
            InternetAddress.loopbackIPv4,
            port,
          );
          silent.listen(
            (_) {},
            onDone: () {
              if (!peerClosed.isCompleted) peerClosed.complete(true);
            },
            onError: (_) {
              if (!peerClosed.isCompleted) peerClosed.complete(true);
            },
          );
          // preAuthTimer starts on connect and uses min(deadlines.connect, 3s).
          await peerClosed.future.timeout(const Duration(seconds: 5));
          silent.destroy();
        },
      );
      final result = await runOnDevice(
        device: device,
        app: _stubApp(),
        identity: _identity,
        listener: listener,
        deadlines: const RunDeadlines(
          connect: Duration(milliseconds: 50),
          idle: Duration(seconds: 5),
        ),
      );
      expect(await peerClosed.future, isTrue);
      expect(result.streamEnd, StreamEnd.connectTimeout);
    });

    test('silent journal triggers connect timeout', () async {
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(listener.close);
      final journalCtrl = StreamController<List<int>>();
      addTearDown(journalCtrl.close);
      final result = await runOnDevice(
        device: _FakeJournalingDevice(
          onLaunch: (_) async {},
          onJournal: () => journalCtrl.stream,
        ),
        app: _stubApp(),
        identity: _identity,
        listener: listener,
        deadlines: const RunDeadlines(
          connect: Duration(milliseconds: 50),
          idle: Duration(seconds: 5),
        ),
      );
      expect(result.verdict.outcome, Outcome.incomplete);
      expect(result.streamEnd, StreamEnd.connectTimeout);
    });

    test('recovers via journal after pre-launch disconnect', () async {
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(listener.close);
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
      final connectedAndClosed = Completer<void>();
      final result = await runOnDevice(
        device: _FakeJournalingDevice(
          onLaunch: (port) async {
            final app = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            app.write(beginRecord + outputRecord);
            await app.flush();
            await app.close();
            // Ensure disconnect fires before launch returns.
            await app.done;
            connectedAndClosed.complete();
          },
          onJournal: () => Stream.value(
            utf8.encode(
              '$beginRecord$outputRecord$cleanupRecord$terminalRecord',
            ),
          ),
        ),
        app: _stubApp(),
        identity: _identity,
        listener: listener,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );
      await connectedAndClosed.future;
      expect(result.verdict.outcome, Outcome.pass);
    });

    test('malformed line during journal prefix replay aborts failover', () async {
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(listener.close);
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
      final result = await runOnDevice(
        device: _FakeJournalingDevice(
          onLaunch: (port) async {
            final app = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            app.write(beginRecord + outputRecord);
            await app.flush();
            await app.close();
          },
          onJournal: () => Stream.value(
            utf8.encode(
              '$beginRecord'
              'CTR_RUNTIME {not-json}\n'
              '$outputRecord'
              '${_record({'event': 'terminal', 'outcome': 'pass', 'assertions': 0})}',
            ),
          ),
        ),
        app: _stubApp(),
        identity: _identity,
        listener: listener,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );
      expect(result.verdict.outcome, Outcome.incomplete);
      expect(result.streamEnd, StreamEnd.closed);
    });

    test('input stream error closes host sending side cleanly', () async {
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(listener.close);
      final device = _FakeDevice(
        accepts: (_) => true,
        onLaunch: (port) async {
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
            (_) {},
            onDone: () async {
              app.write(
                _record({'event': 'output', 'text': 'eof'}) +
                    _record({
                      'event': 'assert',
                      'name': 'cleanup',
                      'status': 'pass',
                    }) +
                    _record({
                      'event': 'terminal',
                      'outcome': 'pass',
                      'assertions': 1,
                    }),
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
        input: () => Stream<List<int>>.error(StateError('stdin boom')),
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );
      expect(result.verdict.outcome, Outcome.pass);
      expect(result.verdict.output, ['eof']);
    });

    test('discoverConsole emits ReturningTransport.notFoundMessage when 0 '
        'paired consoles respond', () async {
      final transport = _FakeReturningTransport(
        <String>[],
        customNotFound: 'No paired console found custom.',
      );
      final prompt = StringBuffer();
      await expectLater(
        discoverConsole(
          transport,
          wait: const Duration(milliseconds: 10),
          prompt: prompt,
        ),
        throwsA(
          isA<DartbrewException>()
              .having((e) => e.exitCode, 'exitCode', 1)
              .having(
                (e) => e.message,
                'message',
                'No paired console found custom.',
              ),
        ),
      );
      expect(prompt.toString(), contains('Paired discovery prompt.'));
    });
  });

  group('secondary socket demux', () {
    test(
      'hands valid secondary socket after promotion to acceptor with remainder '
      'and drops bad token, oversize line, timeout, and wrong peer without '
      'affecting primary stream',
      () async {
        final listener = await RawServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        final token = 'a' * 64;
        final acceptedBytes = Completer<String>();
        final primaryPromoted = Completer<void>();
        final acceptor = _TestSecondaryAcceptor(
          expectedLine: 'CTR_HYBRID_AUTH $token',
          authTimeout: const Duration(milliseconds: 200),
          onAccept: (socket, remainder, data) {
            final collected = <int>[...remainder];
            if (utf8.decode(collected).contains('\n')) {
              if (!acceptedBytes.isCompleted) {
                acceptedBytes.complete(utf8.decode(collected));
              }
              return;
            }
            late final StreamSubscription<Uint8List> sub;
            sub = data.listen((chunk) {
              collected.addAll(chunk);
              if (utf8.decode(collected).contains('\n')) {
                if (!acceptedBytes.isCompleted) {
                  acceptedBytes.complete(utf8.decode(collected));
                }
              }
            }, onDone: () => sub.cancel().ignore());
          },
        );
        var peers = 0;
        final device = _FakeDevice(
          // Reject the 5th peer (foreign peer test) while accepting primary & others.
          accepts: (_) => ++peers != 5,
          onLaunch: (port) async {
            final app = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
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
            app.write(_record({'event': 'output', 'text': 'promoted'}));
            await app.flush();
            await primaryPromoted.future.timeout(const Duration(seconds: 5));

            // 2nd peer: bad token -> closed without hurting primary.
            final bad = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            bad.write('CTR_HYBRID_AUTH ${'0' * 64}\n');
            await bad.flush();
            expect(
              await _closedByHost(bad, const Duration(seconds: 2)),
              isTrue,
            );

            // 3rd peer: oversize auth line -> closed.
            final big = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            big.write('CTR_HYBRID_AUTH ${'a' * 300}\n');
            await big.flush();
            expect(
              await _closedByHost(big, const Duration(seconds: 2)),
              isTrue,
            );

            // 4th peer: silent past authTimeout -> closed.
            final silent = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            expect(
              await _closedByHost(silent, const Duration(seconds: 2)),
              isTrue,
            );

            // 5th peer: rejected by acceptsPeer -> closed.
            final foreign = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            expect(
              await _closedByHost(foreign, const Duration(seconds: 2)),
              isTrue,
            );

            // 6th peer: valid token with pipelined remainder.
            final hybrid = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            hybrid.write('CTR_HYBRID_AUTH $token\npipelined-');
            await hybrid.flush();
            hybrid.write('rest\n');
            await hybrid.flush();
            expect(
              await acceptedBytes.future.timeout(const Duration(seconds: 5)),
              'pipelined-rest\n',
            );
            hybrid.destroy();

            // Primary stream completes cleanly.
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

        final result = await runOnDevice(
          device: device,
          app: _stubApp(),
          identity: _identity,
          listener: listener,
          secondaryAcceptor: acceptor,
          onOutput: (text) {
            if (text == 'promoted' && !primaryPromoted.isCompleted) {
              primaryPromoted.complete();
            }
          },
          deadlines: const RunDeadlines(
            connect: Duration(seconds: 5),
            idle: Duration(seconds: 5),
          ),
        );
        expect(result.verdict.outcome, Outcome.pass);
        expect(result.verdict.output, ['promoted', 'hello']);
      },
    );

    test('migrates a pre-promotion secondary socket across _promote without '
        'dropping it', () async {
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(listener.close);
      final token = 'b' * 64;
      final acceptedBytes = Completer<String>();
      final primaryPromoted = Completer<void>();
      final acceptor = _TestSecondaryAcceptor(
        expectedLine: 'CTR_HYBRID_AUTH $token',
        authTimeout: const Duration(seconds: 2),
        onAccept: (socket, remainder, data) {
          final collected = <int>[...remainder];
          if (utf8.decode(collected).contains('\n')) {
            if (!acceptedBytes.isCompleted) {
              acceptedBytes.complete(utf8.decode(collected));
            }
            return;
          }
          late final StreamSubscription<Uint8List> sub;
          sub = data.listen((chunk) {
            collected.addAll(chunk);
            if (utf8.decode(collected).contains('\n')) {
              if (!acceptedBytes.isCompleted) {
                acceptedBytes.complete(utf8.decode(collected));
              }
            }
          }, onDone: () => sub.cancel().ignore());
        },
      );
      final device = _FakeDevice(
        accepts: (_) => true,
        onLaunch: (port) async {
          // Open secondary BEFORE primary sends begin, sending partial auth line.
          final earlyHybrid = await Socket.connect(
            InternetAddress.loopbackIPv4,
            port,
          );
          earlyHybrid.write('CTR_HYBRID_');
          await earlyHybrid.flush();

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
          app.write(_record({'event': 'output', 'text': 'promoted'}));
          await app.flush();
          await primaryPromoted.future.timeout(const Duration(seconds: 5));

          // Finish secondary auth line AFTER primary promotion migrated it.
          earlyHybrid.write('AUTH $token\nmigrated-ok\n');
          await earlyHybrid.flush();
          expect(
            await acceptedBytes.future.timeout(const Duration(seconds: 5)),
            'migrated-ok\n',
          );
          earlyHybrid.destroy();

          app.write(
            [
              _record({'event': 'assert', 'name': 'cleanup', 'status': 'pass'}),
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
      final result = await runOnDevice(
        device: device,
        app: _stubApp(),
        identity: _identity,
        listener: listener,
        secondaryAcceptor: acceptor,
        onOutput: (text) {
          if (text == 'promoted' && !primaryPromoted.isCompleted) {
            primaryPromoted.complete();
          }
        },
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );
      expect(result.verdict.outcome, Outcome.pass);
    });

    test(
      'refuses secondary connections after promotion when no acceptor is set',
      () async {
        final listener = await RawServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        bool? secondaryClosed;
        final device = _FakeDevice(
          accepts: (_) => true,
          onLaunch: (port) async {
            final app = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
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

            final extra = await Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
            );
            extra.write('CTR_HYBRID_AUTH ${'a' * 64}\n');
            await extra.flush();
            secondaryClosed = await _closedByHost(
              extra,
              const Duration(seconds: 2),
            );
            extra.destroy();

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
        expect(secondaryClosed, isTrue);
        expect(result.verdict.outcome, Outcome.pass);
      },
    );
  });

  group('runOnDevice TLS session', () {
    test('upgrades peers via TlsSession, drops plaintext peers, supports '
        'secondary hybrid TLS sockets, and enforces anti-downgrade on '
        'vm_service', () async {
      final tls = TlsSession.generate();
      final otherTls = TlsSession.generate();
      final tlsIdentity = RunIdentity(
        schema: 2,
        runId: 'f' * 32,
        fixture: 'hello',
        mode: BuildMode.jit,
        compatibility: 'ctr-jit-1',
        artifactSha256: 'a',
        buildId: 'b',
        environment: RunEnvironment.hardware,
        hostTlsSha256: tls.fingerprintSha256,
      );
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(listener.close);

      final secondaryAuth = Completer<String>();
      final vmServices = <VmServiceUri>[];
      final expectedToken = 'd' * 64;
      final device = _FakeDevice(
        accepts: (addr) => addr == InternetAddress.loopbackIPv4,
        onLaunch: (port) async {
          // Plaintext peer must fail handshake / be dropped.
          final plain = await Socket.connect(
            InternetAddress.loopbackIPv4,
            port,
          );
          plain.write(
            'CTR_RUNTIME ${jsonEncode({'event': 'begin', 'run_id': tlsIdentity.runId, 'schema': 2, 'fixture': 'hello', 'mode': 'jit', 'compatibility': 'ctr-jit-1', 'artifact_sha256': 'a', 'build_id': 'b', 'environment': 'hardware'})}\n',
          );
          await plain.flush();
          unawaited(
            _closedByHost(
              plain,
              const Duration(seconds: 2),
            ).then((_) => plain.destroy()),
          );

          // Wrong-pin client must fail handshake.
          await expectLater(
            connectPinnedSecureSocket(
              InternetAddress.loopbackIPv4,
              port,
              fingerprintSha256: otherTls.fingerprintSha256,
              timeout: const Duration(seconds: 2),
            ),
            throwsA(isA<HandshakeException>()),
          );

          // Valid pinned primary + secondary sockets succeed.
          final primary = await connectPinnedSecureSocket(
            InternetAddress.loopbackIPv4,
            port,
            fingerprintSha256: tls.fingerprintSha256,
          );
          String rec(Map<String, Object?> fields) =>
              'CTR_RUNTIME ${jsonEncode({...fields, 'run_id': tlsIdentity.runId})}\n';
          primary.write(
            rec({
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
          primary.write(
            rec({
              'event': 'vm_service',
              'uri': 'https://127.0.0.1:8181/tok/',
              'tls_sha256': tls.fingerprintSha256,
            }),
          );
          await primary.flush();

          final secondary = await connectPinnedSecureSocket(
            InternetAddress.loopbackIPv4,
            port,
            fingerprintSha256: tls.fingerprintSha256,
          );
          secondary.write('CTR_HYBRID_AUTH $expectedToken\n');
          await secondary.flush();
          await secondaryAuth.future.timeout(const Duration(seconds: 2));
          secondary.destroy();

          primary.write(rec({'event': 'output', 'text': 'tls-ok'}));
          primary.write(
            rec({'event': 'assert', 'name': 'cleanup', 'status': 'pass'}),
          );
          primary.write(
            rec({'event': 'terminal', 'outcome': 'pass', 'assertions': 1}),
          );
          await primary.flush();
          await primary.close();
        },
      );

      final result = await runOnDevice(
        device: device,
        app: _stubApp(),
        identity: tlsIdentity,
        listener: listener,
        tlsSession: tls,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
        onVmService: vmServices.add,
        secondaryAcceptor: _TestSecondaryAcceptor(
          expectedLine: 'CTR_HYBRID_AUTH $expectedToken',
          authTimeout: const Duration(seconds: 2),
          onAccept: (socket, remainder, data) {
            if (!secondaryAuth.isCompleted) {
              secondaryAuth.complete(expectedToken);
            }
            socket.destroy();
          },
        ),
      );
      expect(result.verdict.outcome, Outcome.pass);
      expect(result.verdict.output, ['tls-ok']);
      expect(vmServices.single.isSecure, isTrue);
      expect(vmServices.single.tlsFingerprint, tls.fingerprintSha256);

      // Anti-downgrade: plaintext vm_service rejected on TLS run.
      final downgradeListener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(downgradeListener.close);
      final downgradeDevice = _FakeDevice(
        accepts: (addr) => addr == InternetAddress.loopbackIPv4,
        onLaunch: (port) async {
          final primary = await connectPinnedSecureSocket(
            InternetAddress.loopbackIPv4,
            port,
            fingerprintSha256: tls.fingerprintSha256,
          );
          String rec(Map<String, Object?> fields) =>
              'CTR_RUNTIME ${jsonEncode({...fields, 'run_id': tlsIdentity.runId})}\n';
          primary.write(
            rec({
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
          primary.write(
            rec({'event': 'vm_service', 'uri': 'http://127.0.0.1:8181/tok/'}),
          );
          await primary.flush();
          await primary.close();
        },
      );
      final downgradeResult = await runOnDevice(
        device: downgradeDevice,
        app: _stubApp(),
        identity: tlsIdentity,
        listener: downgradeListener,
        tlsSession: tls,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );
      expect(downgradeResult.verdict.outcome, Outcome.incomplete);
      expect(
        downgradeResult.verdict.reason,
        'vm_service missing tls_sha256 for TLS run',
      );
    });

    test('closes stalled flight-1, stalled flight-2, and evicted TLS peers '
        'and forwards stdin with half-close EOF over TLS', () async {
      List<int> tls12ClientHello() {
        const cipherSuites = [0xc0, 0x2b, 0xc0, 0x23, 0xcc, 0xa9];
        const extensions = [
          // supported_groups: secp256r1
          0x00, 0x0a, 0x00, 0x04, 0x00, 0x02, 0x00, 0x17,
          // ec_point_formats: uncompressed
          0x00, 0x0b, 0x00, 0x02, 0x01, 0x00,
          // signature_algorithms: ecdsa_secp256r1_sha256
          0x00, 0x0d, 0x00, 0x04, 0x00, 0x02, 0x04, 0x03,
        ];
        final body = <int>[
          0x03, 0x03, // TLS 1.2
          ...List.filled(32, 0x11),
          0x00, // session id length
          0x00, cipherSuites.length, ...cipherSuites,
          0x01, 0x00, // null compression
          0x00, extensions.length, ...extensions,
        ];
        final handshakeLen = body.length;
        final handshake = <int>[
          0x01,
          (handshakeLen >> 16) & 0xff,
          (handshakeLen >> 8) & 0xff,
          handshakeLen & 0xff,
          ...body,
        ];
        final recLen = handshake.length;
        return [
          0x16,
          0x03,
          0x01,
          (recLen >> 8) & 0xff,
          recLen & 0xff,
          ...handshake,
        ];
      }

      final tls = TlsSession.generate();
      final tlsIdentity = RunIdentity(
        schema: 2,
        runId: 'e' * 32,
        fixture: 'hello',
        mode: BuildMode.jit,
        compatibility: 'ctr-jit-1',
        artifactSha256: 'a',
        buildId: 'b',
        environment: RunEnvironment.hardware,
        hostTlsSha256: tls.fingerprintSha256,
      );
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(listener.close);

      final stdinSeen = StringBuffer();
      late bool flight1Closed;
      late bool flight2Closed;
      late bool oldestEvicted;
      final inputController = StreamController<List<int>>();

      final device = _FakeDevice(
        accepts: (addr) => addr == InternetAddress.loopbackIPv4,
        onLaunch: (port) async {
          // Flight-1 silent peer times out and is closed by host.
          final flight1 = await Socket.connect(
            InternetAddress.loopbackIPv4,
            port,
          );
          flight1Closed = await _closedByHost(
            flight1,
            const Duration(milliseconds: 1200),
          );
          flight1.destroy();

          // Flight-2 peer sends ClientHello, receives ServerHello, then stalls.
          final flight2 = await Socket.connect(
            InternetAddress.loopbackIPv4,
            port,
          );
          final serverHelloSeen = Completer<void>();
          final flight2Done = Completer<void>();
          flight2.listen(
            (chunk) {
              if (chunk.isNotEmpty &&
                  chunk.first == 0x16 &&
                  !serverHelloSeen.isCompleted) {
                serverHelloSeen.complete();
              }
            },
            onDone: () {
              if (!flight2Done.isCompleted) flight2Done.complete();
            },
            onError: (Object _) {
              if (!flight2Done.isCompleted) flight2Done.complete();
            },
          );
          flight2.add(tls12ClientHello());
          await flight2.flush();
          await serverHelloSeen.future.timeout(const Duration(seconds: 2));
          flight2Closed = await flight2Done.future
              .then((_) => true)
              .timeout(
                const Duration(milliseconds: 1200),
                onTimeout: () => false,
              );
          flight2.destroy();

          // Opening 17 silent peers evicts and closes the oldest immediately.
          final silentPeers = <Socket>[];
          try {
            for (var i = 0; i < 17; i++) {
              silentPeers.add(
                await Socket.connect(InternetAddress.loopbackIPv4, port),
              );
            }
            oldestEvicted = await _closedByHost(
              silentPeers.first,
              const Duration(milliseconds: 150),
            );
          } finally {
            for (final peer in silentPeers) {
              peer.destroy();
            }
          }

          // Live TLS stdin forwarding + write-side half-close EOF.
          final primary = await connectPinnedSecureSocket(
            InternetAddress.loopbackIPv4,
            port,
            fingerprintSha256: tls.fingerprintSha256,
          );
          String rec(Map<String, Object?> fields) =>
              'CTR_RUNTIME ${jsonEncode({...fields, 'run_id': tlsIdentity.runId})}\n';
          primary.write(
            rec({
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
          await primary.flush();
          inputController.add(utf8.encode('hello-over-tls'));
          await inputController.close();
          await for (final chunk in primary.timeout(
            const Duration(seconds: 2),
          )) {
            stdinSeen.write(utf8.decode(chunk));
          }
          // After host half-close EOF, app can still send terminal record.
          primary.write(
            rec({'event': 'assert', 'name': 'cleanup', 'status': 'pass'}),
          );
          primary.write(
            rec({'event': 'terminal', 'outcome': 'pass', 'assertions': 1}),
          );
          await primary.flush();
          await primary.close();
        },
      );

      final result = await runOnDevice(
        device: device,
        app: _stubApp(),
        identity: tlsIdentity,
        listener: listener,
        tlsSession: tls,
        input: () => inputController.stream,
        deadlines: const RunDeadlines(
          connect: Duration(milliseconds: 250),
          idle: Duration(seconds: 5),
        ),
      );
      expect(flight1Closed, isTrue, reason: 'flight-1 peer was not closed');
      expect(flight2Closed, isTrue, reason: 'flight-2 peer was not closed');
      expect(oldestEvicted, isTrue, reason: 'evicted peer was not closed');
      expect(stdinSeen.toString(), 'hello-over-tls');
      expect(result.verdict.outcome, Outcome.pass);
    });

    for (final useTls in [false, true]) {
      test('RawPeerConnection preserves buffered bytes across readClosed while '
          'paused (${useTls ? 'TLS' : 'plaintext'})', () async {
        final listener = await RawServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        final tls = useTls ? TlsSession.generate() : null;
        final received = <int>[];
        final done = Completer<void>();
        final subscriptionReady = Completer<StreamSubscription<Uint8List>>();
        final acceptSub = listener.listen((raw) async {
          final RawSocket serverRaw = tls != null
              ? await RawSecureSocket.secureServer(
                  raw,
                  tls.serverSecurityContext(),
                )
              : raw;
          final connection = RawPeerConnection(serverRaw);
          final sub = connection.stream.listen(
            received.addAll,
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
          sub.pause();
          if (!subscriptionReady.isCompleted) {
            subscriptionReady.complete(sub);
          }
        });
        addTearDown(acceptSub.cancel);

        final Socket client = useTls
            ? await SecureSocket.connect(
                InternetAddress.loopbackIPv4,
                listener.port,
                onBadCertificate: (_) => true,
              )
            : await Socket.connect(InternetAddress.loopbackIPv4, listener.port);
        addTearDown(client.destroy);
        final sub = await subscriptionReady.future.timeout(
          const Duration(seconds: 5),
        );
        client.write('paused-payload-before-eof\n');
        await client.flush();
        await client.close();
        sub.resume();
        await done.future.timeout(const Duration(seconds: 5));
        expect(utf8.decode(received), 'paused-payload-before-eof\n');
        await sub.cancel();
      });
    }

    test('RawPeerConnection preserves buffered bytes when readClosed arrives '
        'while paused', () async {
      final listener = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(listener.close);
      final accepted = Completer<_EventInjectingRawSocket>();
      final acceptSub = listener.listen((raw) {
        if (!accepted.isCompleted) {
          accepted.complete(_EventInjectingRawSocket(raw));
        }
      });
      addTearDown(acceptSub.cancel);

      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        listener.port,
      );
      addTearDown(client.destroy);
      final wrapped = await accepted.future.timeout(const Duration(seconds: 5));
      client.write('paused-payload-before-eof\n');
      await client.flush();
      await client.close();
      await wrapped.bytesReady.future.timeout(const Duration(seconds: 5));

      final connection = RawPeerConnection(wrapped);
      final received = <int>[];
      final done = Completer<void>();
      final sub = connection.stream.listen(
        received.addAll,
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
      );
      sub.pause();
      wrapped.emit(RawSocketEvent.readClosed);
      await Future<void>.value();
      sub.resume();
      await done.future.timeout(const Duration(seconds: 5));
      expect(utf8.decode(received), 'paused-payload-before-eof\n');
      await sub.cancel();
    });
  });
}

final class _EventInjectingRawSocket implements RawSocket {
  final RawSocket _inner;
  final _events = StreamController<RawSocketEvent>();
  final bytesReady = Completer<void>();
  late final StreamSubscription<RawSocketEvent> _innerSub;
  var _readEventsEnabled = true;
  var _writeEventsEnabled = true;

  _EventInjectingRawSocket(this._inner) {
    _innerSub = _inner.listen(
      (_) {
        if (!bytesReady.isCompleted && _inner.available() > 0) {
          _inner.readEventsEnabled = false;
          _innerSub.pause();
          bytesReady.complete();
        }
      },
      onError: _events.addError,
      onDone: () {
        if (!_events.isClosed) unawaited(_events.close());
      },
    );
  }

  void emit(RawSocketEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  @override
  StreamSubscription<RawSocketEvent> listen(
    void Function(RawSocketEvent event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _events.stream.listen(
    onData,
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
  bool get readEventsEnabled => _readEventsEnabled;
  @override
  set readEventsEnabled(bool value) {
    _readEventsEnabled = value;
  }

  @override
  bool get writeEventsEnabled => _writeEventsEnabled;
  @override
  set writeEventsEnabled(bool value) {
    _writeEventsEnabled = value;
  }

  @override
  int available() => _inner.available();
  @override
  Uint8List? read([int? len]) => _inner.read(len);
  @override
  int write(List<int> buffer, [int offset = 0, int? count]) =>
      _inner.write(buffer, offset, count);
  @override
  void shutdown(SocketDirection direction) => _inner.shutdown(direction);
  @override
  Future<RawSocket> close() async {
    await _innerSub.cancel();
    if (!_events.isClosed) await _events.close();
    return _inner.close();
  }

  @override
  Never noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation) as Never;
}

final class _TestSecondaryAcceptor implements SecondarySocketAcceptor {
  final String expectedLine;
  final void Function(PeerConnection, List<int>, Stream<Uint8List>) onAccept;

  @override
  final Duration authTimeout;

  @override
  int get maxAuthLineBytes => 256;

  _TestSecondaryAcceptor({
    required this.expectedLine,
    required this.authTimeout,
    required this.onAccept,
  });

  @override
  bool authenticate(String line) => line == expectedLine;

  @override
  void accept(
    PeerConnection connection,
    List<int> remainder,
    Stream<Uint8List> data,
  ) => onAccept(connection, remainder, data);
}

final class _FakeReturningTransport implements ReturningTransport {
  final List<String> calls;
  final bool failUpload;
  final String customNotFound;

  _FakeReturningTransport(
    this.calls, {
    this.failUpload = false,
    this.customNotFound = 'not found',
  });

  @override
  String discoveryPrompt(Duration wait) => 'Paired discovery prompt.';

  @override
  String notFoundMessage(Duration wait) => customNotFound;

  @override
  Stream<InternetAddress> discover(Duration wait) => const Stream.empty();

  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) async {
    calls.add('upload');
    if (failUpload) {
      throw const DartbrewException(1, 'upload failed');
    }
  }

  @override
  Future<void> waitForReturn(InternetAddress device, String runId) async {
    calls.add('waitForReturn:$runId');
  }
}

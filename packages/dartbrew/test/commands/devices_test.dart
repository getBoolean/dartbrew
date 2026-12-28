import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartbrew/src/commands/devices.dart';
import 'package:dartbrew/src/device/transport.dart';
import 'package:dartbrew/src/targets/ctr/azahar.dart';
import 'package:dartbrew/src/targets/ctr/netloader.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/fake_console.dart';
import '../support/test_folder.dart';

class DevicesRun {
  final int? code;
  final String out;
  final String err;
  DevicesRun(this.code, this.out, this.err);
}

/// Runs `devices` with [client]; Azahar is looked for only in [environment]
/// (none by default), so an installed Azahar does not change the output.
Future<DevicesRun> runDevices(
  NetloaderClient client,
  List<String> args, {
  Map<String, String> environment = const {},
}) async {
  final out = StringBuffer();
  final err = StringBuffer();
  final runner = CommandRunner<int>('dartbrew', 'test')
    ..addCommand(
      devicesCommand(
        transport: () => client,
        azaharHost: AzaharHost(
          environment: environment,
          operatingSystem: Platform.operatingSystem,
          currentDirectory: testFolder('dartbrew-devices-cwd-').path,
        ),
        out: out,
        err: err,
      ),
    );
  final code = await runner.run(['devices', ...args]);
  return DevicesRun(code, out.toString(), err.toString());
}

NetloaderClient loopbackClient({required int port, int replyPort = 0}) =>
    NetloaderClient(
      port: port,
      replyPort: replyPort,
      receiveAddress: InternetAddress.loopbackIPv4,
      broadcastAddress: InternetAddress.loopbackIPv4,
      interfaceAddresses: () async => [InternetAddress.loopbackIPv4],
    );

/// Answers `3dsboot` with `boot3ds` sent to [replyPort], like a console.
Future<RawDatagramSocket> fakeConsole(int replyPort) async {
  final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  socket.listen((event) {
    if (event != RawSocketEvent.read) return;
    for (var d = socket.receive(); d != null; d = socket.receive()) {
      if (ascii.decode(d.data, allowInvalid: true) == '3dsboot') {
        socket.send(ascii.encode('boot3ds'), d.address, replyPort);
      }
    }
  });
  return socket;
}

void main() {
  test('one console is listed by IP and exits 0', () async {
    final replyPort = await freeUdpPort();
    final console = await fakeConsole(replyPort);
    addTearDown(console.close);

    final r = await runDevices(
      loopbackClient(port: console.port, replyPort: replyPort),
      ['--target', 'ctr', '--wait', '0.5'],
    );

    expect(r.code, 0);
    expect(r.out, contains('Found 1 device:'));
    expect(r.out, contains('console  127.0.0.1'));
    expect(r.err, isEmpty);
  });

  test('no console prints netloader and firewall guidance, exits 0', () async {
    final r = await runDevices(loopbackClient(port: await freeUdpPort()), [
      '--wait',
      '0.3',
    ]);

    expect(r.code, 0);
    expect(r.out, contains('No devices found.'));
    expect(r.out, contains('Homebrew Launcher and press Y'));
    expect(r.out, contains('UDP port 17491'));
  });

  test('a busy reply port prints an error naming it and exits 1', () async {
    final blocker = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      reuseAddress: false,
    );
    addTearDown(blocker.close);

    final r = await runDevices(
      loopbackClient(port: await freeUdpPort(), replyPort: blocker.port),
      ['--wait', '0.3'],
    );

    expect(r.code, 1);
    expect(r.err, contains('UDP port ${blocker.port}'));
  });

  test(
    'Azahar found through DARTBREW_AZAHAR is listed with its path',
    () async {
      final dir = testFolder('dartbrew-devices-');
      final azahar = File(p.join(dir.path, 'azahar.exe'))
        ..writeAsStringSync('');

      final r = await runDevices(
        loopbackClient(port: await freeUdpPort()),
        ['--wait', '0.3'],
        environment: {'DARTBREW_AZAHAR': azahar.path},
      );

      expect(r.code, 0);
      expect(r.out, contains('Found 1 device:'));
      expect(r.out, contains('azahar   ${azahar.path}'));
    },
  );

  test('Azahar found on PATH is listed', () async {
    final dir = testFolder('dartbrew-devices-');
    final name = Platform.isWindows ? 'azahar.exe' : 'azahar';
    final azahar = File(p.join(dir.path, name))..writeAsStringSync('');

    final r = await runDevices(
      loopbackClient(port: await freeUdpPort()),
      ['--wait', '0.3'],
      environment: {'PATH': dir.path},
    );

    expect(r.code, 0);
    expect(r.out, contains('azahar   ${azahar.path}'));
  });

  test('an unknown --target is a usage error', () async {
    await expectLater(
      runDevices(loopbackClient(port: 1), ['--target', 'ntr']),
      throwsA(isA<UsageException>()),
    );
  });

  test('a non-numeric or non-finite --wait is a usage error', () async {
    for (final bad in ['soon', 'NaN', 'Infinity', '-Infinity', '-1']) {
      await expectLater(
        runDevices(loopbackClient(port: 1), ['--wait', bad]),
        throwsA(isA<UsageException>()),
      );
    }
  });

  test('stray positional arguments are a usage error', () async {
    await expectLater(
      runDevices(loopbackClient(port: 1), ['extra']),
      throwsA(
        isA<UsageException>().having(
          (e) => e.message,
          'message',
          contains('devices takes no arguments.'),
        ),
      ),
    );
  });

  test('plural heading when two devices are found', () async {
    final replyPort = await freeUdpPort();
    final console = await fakeConsole(replyPort);
    addTearDown(console.close);
    final dir = testFolder('dartbrew-devices-plural-');
    final azahar = File(p.join(dir.path, 'azahar.exe'))..writeAsStringSync('');

    final r = await runDevices(
      loopbackClient(port: console.port, replyPort: replyPort),
      ['--wait', '0.5'],
      environment: {'DARTBREW_AZAHAR': azahar.path},
    );

    expect(r.code, 0);
    expect(r.out, contains('Found 2 devices:'));
    expect(r.out, contains('console  127.0.0.1'));
    expect(r.out, contains('azahar   ${azahar.path}'));
  });

  test(
    '--link empty result prints notFoundMessage and suppresses Azahar',
    () async {
      final dir = testFolder('dartbrew-devices-link-');
      final azahar = File(p.join(dir.path, 'azahar.exe'))
        ..writeAsStringSync('');
      final out = StringBuffer();
      final err = StringBuffer();
      final runner = CommandRunner<int>('dartbrew', 'test')
        ..addCommand(
          devicesCommand(
            transport: () => loopbackClient(port: 1),
            linkTransport: () => _EmptyReturningTransport(),
            azaharHost: AzaharHost(
              environment: {'DARTBREW_AZAHAR': azahar.path},
              operatingSystem: Platform.operatingSystem,
              currentDirectory: dir.path,
            ),
            out: out,
            err: err,
          ),
        );
      final code = await runner.run(['devices', '--link', '--wait', '0.2']);
      expect(code, 0);
      expect(out.toString(), 'No paired link found after 200ms.\n');
      expect(out.toString(), isNot(contains('azahar')));
      expect(err.toString(), isEmpty);
    },
  );
}

final class _EmptyReturningTransport implements ReturningTransport {
  @override
  String discoveryPrompt(Duration wait) => 'Looking for link.';

  @override
  String notFoundMessage(Duration wait) =>
      'No paired link found after ${wait.inMilliseconds}ms.';

  @override
  Stream<InternetAddress> discover(Duration wait) => const Stream.empty();

  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) => throw StateError('no upload expected');

  @override
  Future<void> waitForReturn(InternetAddress device, String runId) async {}
}

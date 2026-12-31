import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/src/device/device.dart';
import 'package:dartbrew/src/device/device_choice.dart';
import 'package:dartbrew/src/device/device_runner.dart';
import 'package:dartbrew/src/device/run_identity.dart';
import 'package:dartbrew/src/device/tls_session.dart';
import 'package:dartbrew/src/device/transport.dart';
import 'package:dartbrew/src/device/verdict.dart';
import 'package:dartbrew/src/errors.dart';
import 'package:dartbrew/src/hot_reload/vm_service_uri.dart';
import 'package:dartbrew/src/targets/ctr/paired_link.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/ctr_build_stubs.dart';
import '../support/test_folder.dart';

void _writeProject(Directory project) {
  File(
    p.join(project.path, 'pubspec.yaml'),
  ).writeAsStringSync('name: runner_app\n');
  File(p.join(project.path, 'bin', 'main.dart'))
    ..createSync(recursive: true)
    ..writeAsStringSync('void main() {}\n');
  writeFreshPackageManifests(project.path, packageName: 'runner_app');
}

DeviceRunSettings _settings(
  Directory project,
  String sdkPath, {
  bool paired = false,
  bool tls = true,
  int hostPort = defaultHostPort,
}) => DeviceRunSettings(
  mode: BuildMode.jit,
  device: ConsoleAt(InternetAddress.loopbackIPv4),
  paired: paired,
  tls: tls,
  wait: Duration.zero,
  timeout: null,
  hostPort: hostPort,
  project: project.path,
  offline: true,
  sdkPath: sdkPath,
);

Map<String, String> _backfillProgramFields(File app, Map<String, String> args) {
  final programAsm = File(p.join(app.parent.path, 'work', 'program.S'));
  final source = programAsm.readAsStringSync();
  String? readLabel(String label) {
    final match = RegExp(
      '$label:\\r?\\n\\.asciz ("(?:[^"\\\\]|\\\\.)*")',
    ).firstMatch(source);
    if (match == null) return null;
    return jsonDecode(match.group(1)!) as String;
  }

  return {
    'fixture': ?readLabel('ctr_fixture'),
    'mode': ?readLabel('ctr_mode'),
    'compatibility': ?readLabel('ctr_compatibility'),
    'build_id': ?readLabel('ctr_build_id'),
    ...args,
  };
}

final class _LoopbackTransport implements DeviceTransport {
  List<String>? launchedArguments;

  @override
  Stream<InternetAddress> discover(Duration wait) => const Stream.empty();

  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) async {
    launchedArguments = List.of(arguments);
    final hostPortArg = arguments.firstWhere(
      (a) => a.startsWith('--ctr-host-port='),
    );
    final hostPort = int.parse(
      hostPortArg.substring('--ctr-host-port='.length),
    );
    final hostTlsArg = arguments
        .where((a) => a.startsWith('--ctr-host-tls='))
        .firstOrNull;
    final hostTls = hostTlsArg?.substring('--ctr-host-tls='.length);
    final argFields = <String, String>{};
    for (final arg in arguments) {
      if (arg.startsWith('--ctr-run=')) {
        final pair = arg.substring('--ctr-run='.length);
        final eq = pair.indexOf('=');
        argFields[pair.substring(0, eq)] = pair.substring(eq + 1);
      }
    }
    final fields = _backfillProgramFields(app, argFields);
    final socket = hostTls != null
        ? await connectPinnedSecureSocket(
            InternetAddress.loopbackIPv4,
            hostPort,
            fingerprintSha256: hostTls,
          )
        : await Socket.connect(InternetAddress.loopbackIPv4, hostPort);
    String encode(Map<String, Object?> payload) =>
        'CTR_RUNTIME ${jsonEncode({...payload, 'run_id': fields['run_id']})}\n';
    socket.write(
      encode({
        'event': 'begin',
        'schema': int.parse(fields['schema']!),
        'fixture': fields['fixture'],
        'mode': fields['mode'],
        'compatibility': fields['compatibility'],
        'artifact_sha256': fields['artifact_sha256'],
        'build_id': fields['build_id'],
        'environment': fields['environment'],
      }),
    );
    socket.write(
      encode({
        'event': 'vm_service',
        'uri': hostTls != null
            ? 'https://127.0.0.1:8181/secret-token/'
            : 'http://127.0.0.1:8181/secret-token/',
        'tls_sha256': ?hostTls,
      }),
    );
    socket.write(encode({'event': 'isolate_state', 'state': 'running'}));
    socket.write(encode({'event': 'output', 'text': 'ready'}));
    socket.write(
      encode({'event': 'assert', 'name': 'cleanup', 'status': 'pass'}),
    );
    socket.write(
      encode({'event': 'terminal', 'outcome': 'pass', 'assertions': 1}),
    );
    await socket.flush();
    await socket.close();
  }
}

void main() {
  test('RunIdentity emits vmService flags only in launcherArguments', () {
    final options = VmServiceLaunchOptions(port: 8181, stayResident: true);
    final identity = RunIdentity(
      schema: 2,
      runId: 'a' * 32,
      fixture: 'app',
      mode: BuildMode.jit,
      compatibility: 'compat',
      artifactSha256: 'b' * 64,
      buildId: 'c' * 64,
      environment: RunEnvironment.hardware,
      vmService: options,
    );
    final args = identity.launcherArguments(17491);
    expect(args, contains('--ctr-vm-service=8181'));
    expect(args, contains('--ctr-stay-resident'));

    final dir = testFolder('run-id-vm-service-');
    identity.writeRunRecord(dir.path);
    final runJson = File(p.join(dir.path, 'run.json')).readAsStringSync();
    expect(runJson, isNot(contains('vm_service')));
    expect(runJson, isNot(contains('vmService')));
    expect(identity.runConfig(), isNot(contains('vm_service')));
    expect(identity.runConfig(), isNot(contains('stay_resident')));
    expect(
      identity.matchesBegin({
        'schema': 2,
        'run_id': 'a' * 32,
        'fixture': 'app',
        'mode': 'jit',
        'compatibility': 'compat',
        'artifact_sha256': 'b' * 64,
        'build_id': 'c' * 64,
        'environment': 'hardware',
      }),
      isTrue,
    );
    expect(() => VmServiceLaunchOptions(port: -1), throwsRangeError);
    expect(() => VmServiceLaunchOptions(port: 65536), throwsRangeError);
  });

  test(
    'DeviceRunner validates worst-case Rosalina argv budget for vmService port 0 before building',
    () async {
      final sdk = ctrBuildSdk();
      final project = testFolder('runner-budget-');
      _writeProject(project);
      final entry = p.join(project.path, 'bin', 'main.dart');

      var kernelCalls = 0;
      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startBuildStub,
      );

      // Compute exact argument length so port=0 (1 byte) would fit while worst-case
      // port=65535 (5 bytes) overflows Rosalina's 1024-byte budget.
      final settings = _settings(project, sdk.root.path, paired: true);
      final baseArgs = RunIdentity(
        schema: 2,
        runId: '0' * 32,
        fixture: 'runner_app',
        mode: BuildMode.jit,
        compatibility: '0' * 64,
        artifactSha256: '0' * 64,
        buildId: '0' * 64,
        environment: RunEnvironment.hardware,
        hostTlsSha256: settings.tls ? '0' * 64 : null,
        vmService: VmServiceLaunchOptions(port: 0, stayResident: true),
      ).launcherArguments(settings.hostPort, isSplitJit: true);
      var baseUsed =
          4 +
          utf8.encode('sdmc:/3ds/dartbrew-link/files/${'0' * 64}.3dsx').length +
          1 +
          utf8.encode('--dartbrew-link=255.255.255.255').length +
          1;
      for (final arg in baseArgs) {
        baseUsed += utf8.encode(arg).length + 1;
      }
      // Adding `--ctr-args=<encoded>` adds `11 + encoded.length + 1`.
      final remainingForEncoded = dartbrewLinkRosalinaArgBytes - baseUsed - 12;
      // Pick appArguments whose base64url JSON length fits port=0 but overflows port=65535 (+4 bytes).
      var padLength = 1;
      String encoded;
      while (true) {
        encoded = encodeRunArguments(['x' * padLength])!;
        if (encoded.length >= remainingForEncoded - 2) break;
        padLength++;
      }
      // Ensure strictly fits with port=0 and overflows with port=65535.
      expect(encoded.length, lessThanOrEqualTo(remainingForEncoded));
      expect(encoded.length + 4, greaterThan(remainingForEncoded));

      await expectLater(
        runner.build(
          settings,
          entry: entry,
          appArguments: ['x' * padLength],
          vmService: VmServiceLaunchOptions(port: 0, stayResident: true),
          kernelCompiler: (_) async {
            kernelCalls++;
          },
          err: StringBuffer(),
        ),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            contains('Rosalina loader block'),
          ),
        ),
      );
      expect(kernelCalls, 0);
    },
  );

  test(
    'DeviceRunner rejects paired split-JIT arguments before building when fixture and build_id push past Rosalina budget',
    () async {
      final sdk = ctrBuildSdk();
      final project = testFolder('runner-splitjit-budget-');
      _writeProject(project);
      final entry = p.join(project.path, 'bin', 'main.dart');
      var kernelCalls = 0;
      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startBuildStub,
      );
      final settings = _settings(project, sdk.root.path, paired: true);
      int usedBytes(bool isSplitJit) {
        final args = RunIdentity(
          schema: 2,
          runId: '0' * 32,
          fixture: 'runner_app',
          mode: BuildMode.jit,
          compatibility: '0' * 64,
          artifactSha256: '0' * 64,
          buildId: '0' * 64,
          environment: RunEnvironment.hardware,
          hostTlsSha256: settings.tls ? '0' * 64 : null,
        ).launcherArguments(settings.hostPort, isSplitJit: isSplitJit);
        var used =
            4 +
            utf8
                .encode('sdmc:/3ds/dartbrew-link/files/${'0' * 64}.3dsx')
                .length +
            1 +
            utf8.encode('--dartbrew-link=255.255.255.255').length +
            1;
        for (final arg in args) {
          used += utf8.encode(arg).length + 1;
        }
        return used;
      }

      final nonSplitRemaining =
          dartbrewLinkRosalinaArgBytes - usedBytes(false) - 12;
      final splitRemaining =
          dartbrewLinkRosalinaArgBytes - usedBytes(true) - 12;
      expect(splitRemaining, lessThan(nonSplitRemaining));
      var padLength = 1;
      String encoded;
      while (true) {
        encoded = encodeRunArguments(['y' * padLength])!;
        if (encoded.length > splitRemaining) break;
        padLength++;
      }
      expect(encoded.length, lessThanOrEqualTo(nonSplitRemaining));

      await expectLater(
        runner.build(
          settings,
          entry: entry,
          appArguments: ['y' * padLength],
          kernelCompiler: (_) async {
            kernelCalls++;
          },
          err: StringBuffer(),
        ),
        throwsA(
          isA<DartbrewException>().having(
            (e) => e.message,
            'message',
            contains('Rosalina loader block'),
          ),
        ),
      );
      expect(kernelCalls, 0);
    },
  );

  test(
    'DeviceRunner skips batch build cache when kernelCompiler is provided and forwards vmService events',
    () async {
      final sdk = ctrBuildSdk();
      final project = testFolder('runner-compiler-');
      _writeProject(project);
      final entry = p.join(project.path, 'bin', 'main.dart');
      final transport = _LoopbackTransport();
      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startDepfileBuildStub,
        transport: () => transport,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );

      // Populate batch cache first.
      final settings = _settings(project, sdk.root.path, hostPort: 0);
      await runner.build(settings, entry: entry, err: StringBuffer());

      // Providing kernelCompiler must bypass the warm batch cache on every call.
      var compilerCalls = 0;
      final vmServices = <VmServiceUri>[];
      final states = <IsolateLifecycleState>[];
      final outputs = <String>[];
      final run = await runner.call(
        settings,
        entry: entry,
        vmService: VmServiceLaunchOptions(port: 8181, stayResident: true),
        kernelCompiler: (request) async {
          compilerCalls++;
          File(request.output).writeAsStringSync('live-kernel-$compilerCalls');
        },
        onOutput: outputs.add,
        onVmService: vmServices.add,
        onIsolateState: states.add,
        err: StringBuffer(),
      );

      expect(compilerCalls, 1);
      expect(
        transport.launchedArguments!.any(
          (arg) => arg.startsWith('--ctr-host-tls='),
        ),
        isTrue,
      );
      expect(transport.launchedArguments, contains('--ctr-vm-service=8181'));
      expect(transport.launchedArguments, contains('--ctr-stay-resident'));
      expect(vmServices.map((uri) => uri.displayHttpUri), [
        'https://127.0.0.1:8181/secret-token/',
      ]);
      expect(
        vmServices.single.httpUri,
        Uri.parse('https://127.0.0.1:8181/secret-token/'),
      );
      expect(vmServices.single.tlsFingerprint, isNotNull);
      expect(states, [IsolateLifecycleState.running]);
      expect(outputs, ['ready']);
      expect(run.result.verdict.output, ['ready']);
      expect(run.result.verdict.outcome, Outcome.pass);

      // Explicit tls: false omits --ctr-host-tls= and uses plaintext.
      final plainTransport = _LoopbackTransport();
      final plainRunner = DeviceRunner(
        environment: sdk.environment,
        start: startDepfileBuildStub,
        transport: () => plainTransport,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );
      final plainServices = <VmServiceUri>[];
      final plainRun = await plainRunner.call(
        _settings(project, sdk.root.path, hostPort: 0, tls: false),
        entry: entry,
        vmService: VmServiceLaunchOptions(port: 8181, stayResident: true),
        kernelCompiler: (request) async {
          File(request.output).writeAsStringSync('plain-kernel');
        },
        onOutput: (_) {},
        onVmService: plainServices.add,
        err: StringBuffer(),
      );
      expect(
        plainTransport.launchedArguments!.any(
          (arg) => arg.startsWith('--ctr-host-tls='),
        ),
        isFalse,
      );
      expect(
        plainServices.single.displayHttpUri,
        'http://127.0.0.1:8181/secret-token/',
      );
      expect(plainServices.single.tlsFingerprint, isNull);
      expect(plainRun.result.verdict.outcome, Outcome.pass);
    },
  );

  test('DeviceRunner validates combined appArguments and hybrid cap pre-build '
      'when not paired', () async {
    final sdk = ctrBuildSdk();
    final project = testFolder('runner-netloader-cap-');
    _writeProject(project);
    final entry = p.join(project.path, 'bin', 'main.dart');
    var kernelCalls = 0;
    final runner = DeviceRunner(
      environment: sdk.environment,
      start: startBuildStub,
    );
    final settings = _settings(project, sdk.root.path, paired: false);
    final hybridArg = HybridLaunchOptions(
      token: '0' * 64,
      port: 65535,
      tlsFingerprint: settings.tls ? '0' * 64 : null,
    ).toArgument(host: '255.255.255.255');
    // Fits alone (<= 2048 encoded bytes) but overflows once hybrid is added.
    final appArgs = ['a' * 1500];
    expect(encodeRunArguments(appArgs), isNotNull);
    expect(
      () => encodeRunArguments([...appArgs, hybridArg]),
      throwsA(isA<DartbrewException>()),
    );

    await expectLater(
      runner.build(
        settings,
        entry: entry,
        appArguments: appArgs,
        enableHybrid: true,
        kernelCompiler: (_) async {
          kernelCalls++;
        },
        err: StringBuffer(),
      ),
      throwsA(isA<DartbrewException>()),
    );
    expect(kernelCalls, 0);
  });

  test(
    'DeviceRunner disposes HybridTestHost before waitForReturn blocks',
    () async {
      final sdk = ctrBuildSdk();
      final project = testFolder('runner-hybrid-dispose-');
      _writeProject(project);
      final entry = p.join(project.path, 'bin', 'main.dart');
      final transport = _HybridReturningTransport();
      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startDepfileBuildStub,
        transport: () => transport,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 5),
          idle: Duration(seconds: 5),
        ),
      );
      final settings = _settings(project, sdk.root.path, hostPort: 0);
      final run = await runner.call(
        settings,
        entry: entry,
        enableHybrid: true,
        kernelCompiler: (request) async {
          File(request.output).writeAsStringSync('live-kernel');
        },
        onOutput: (_) {},
        err: StringBuffer(),
      );
      expect(run.result.verdict.outcome, Outcome.pass);
      expect(transport.hybridClosedBeforeReturn, isTrue);
    },
  );
}

final class _HybridReturningTransport implements ReturningTransport {
  final _hybridClosed = Completer<void>();
  bool hybridClosedBeforeReturn = false;

  @override
  String discoveryPrompt(Duration wait) => 'prompt';

  @override
  String notFoundMessage(Duration wait) => 'not found';

  @override
  Stream<InternetAddress> discover(Duration wait) => const Stream.empty();

  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) async {
    final hostPort = int.parse(
      arguments
          .firstWhere((a) => a.startsWith('--ctr-host-port='))
          .substring('--ctr-host-port='.length),
    );
    final argFields = <String, String>{};
    for (final arg in arguments) {
      if (arg.startsWith('--ctr-run=')) {
        final pair = arg.substring('--ctr-run='.length);
        final eq = pair.indexOf('=');
        argFields[pair.substring(0, eq)] = pair.substring(eq + 1);
      }
    }
    final fields = _backfillProgramFields(app, argFields);
    final encodedArgs = arguments
        .singleWhere((a) => a.startsWith('--ctr-args='))
        .substring('--ctr-args='.length);
    final padded = encodedArgs.padRight(
      encodedArgs.length + (4 - encodedArgs.length % 4) % 4,
      '=',
    );
    final decodedArgs =
        (jsonDecode(utf8.decode(base64Url.decode(padded))) as List)
            .cast<String>();
    final hybridArg = decodedArgs.singleWhere(
      (a) => a.startsWith('--dartbrew-hybrid='),
    );
    final hybridParts = hybridArg
        .substring('--dartbrew-hybrid='.length)
        .split(':');
    final token = hybridParts[2];
    final hostTlsArg = arguments
        .where((a) => a.startsWith('--ctr-host-tls='))
        .firstOrNull;
    final hostTls = hostTlsArg?.substring('--ctr-host-tls='.length);

    final primary = hostTls != null
        ? await connectPinnedSecureSocket(
            InternetAddress.loopbackIPv4,
            hostPort,
            fingerprintSha256: hostTls,
          )
        : await Socket.connect(InternetAddress.loopbackIPv4, hostPort);
    final hybrid = hostTls != null
        ? await connectPinnedSecureSocket(
            InternetAddress.loopbackIPv4,
            hostPort,
            fingerprintSha256: hostTls,
          )
        : await Socket.connect(InternetAddress.loopbackIPv4, hostPort);
    hybrid.listen(
      (_) {},
      onDone: () {
        if (!_hybridClosed.isCompleted) _hybridClosed.complete();
      },
      onError: (_) {
        if (!_hybridClosed.isCompleted) _hybridClosed.complete();
      },
    );

    String encode(Map<String, Object?> payload) =>
        'CTR_RUNTIME ${jsonEncode({...payload, 'run_id': fields['run_id']})}\n';
    primary.write(
      encode({
        'event': 'begin',
        'schema': int.parse(fields['schema']!),
        'fixture': fields['fixture'],
        'mode': fields['mode'],
        'compatibility': fields['compatibility'],
        'artifact_sha256': fields['artifact_sha256'],
        'build_id': fields['build_id'],
        'environment': fields['environment'],
      }),
    );
    await primary.flush();
    hybrid.write('CTR_HYBRID_AUTH $token\n');
    await hybrid.flush();
    primary.write(encode({'event': 'output', 'text': 'ok'}));
    primary.write(
      encode({'event': 'assert', 'name': 'cleanup', 'status': 'pass'}),
    );
    primary.write(
      encode({'event': 'terminal', 'outcome': 'pass', 'assertions': 1}),
    );
    await primary.flush();
    await primary.close();
  }

  @override
  Future<void> waitForReturn(InternetAddress device, String runId) async {
    await _hybridClosed.future.timeout(const Duration(seconds: 2));
    hybridClosedBeforeReturn = true;
  }
}

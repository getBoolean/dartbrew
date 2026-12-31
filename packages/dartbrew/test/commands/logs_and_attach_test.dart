import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:dartbrew/src/commands/attach.dart';
import 'package:dartbrew/src/commands/logs.dart';
import 'package:dartbrew/src/device/tls_session.dart';
import 'package:dartbrew/src/hot_reload/debug_log_formatter.dart';
import 'package:dartbrew/src/hot_reload/devtools_session.dart';
import 'package:dartbrew/src/hot_reload/hot_reload_session.dart';
import 'package:dartbrew/src/hot_reload/terminal_key_controller.dart';
import 'package:dartbrew/src/hot_reload/vm_service_client.dart';
import 'package:dartbrew/src/hot_reload/vm_service_uri.dart';
import 'package:dartbrew/src/process/process.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:dartbrew/src/targets/ctr/build_options.dart';
import 'package:dartbrew/src/targets/ctr/frontend_session.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/ctr_build_stubs.dart';
import '../support/test_folder.dart';

Uint8List _sampleRuntimeLog() {
  final lines = [
    'boot \x1B[31mred\x1B[0m noise ignored in formatted mode',
    'CTR_RUNTIME ${jsonEncode({'event': 'begin', 'schema': 2, 'run_id': 'a' * 32, 'fixture': 'one', 'mode': 'jit', 'environment': 'hardware'})}',
    'CTR_RUNTIME ${jsonEncode({'event': 'output', 'run_id': 'a' * 32, 'text': 'first run line'})}',
    'CTR_RUNTIME ${jsonEncode({'event': 'assert', 'run_id': 'a' * 32, 'name': 'cleanup', 'status': 'pass'})}',
    'CTR_RUNTIME ${jsonEncode({'event': 'terminal', 'run_id': 'a' * 32, 'outcome': 'pass', 'assertions': 1})}',
    'CTR_RUNTIME ${jsonEncode({'event': 'begin', 'schema': 2, 'run_id': 'b' * 32, 'fixture': 'two', 'mode': 'jit', 'environment': 'hardware'})}',
    'CTR_RUNTIME ${jsonEncode({'event': 'vm_service', 'run_id': 'b' * 32, 'uri': 'http://192.168.1.5:8181/secretTok/'})}',
    'CTR_RUNTIME ${jsonEncode({'event': 'output', 'run_id': 'b' * 32, 'text': 'hello \x1B[31mred\x1B[0m world'})}',
    'CTR_RUNTIME ${jsonEncode({'event': 'assert', 'run_id': 'b' * 32, 'name': 'cleanup', 'status': 'pass'})}',
    'CTR_RUNTIME ${jsonEncode({'event': 'terminal', 'run_id': 'b' * 32, 'outcome': 'pass', 'assertions': 1, 'exit_code': 0})}',
  ];
  return Uint8List.fromList(utf8.encode('${lines.join('\n')}\n'));
}

final class _AttachFakeFrontend implements FrontendSessionHandle {
  final String outputDill;
  final List<String> calls = [];
  _AttachFakeFrontend(this.outputDill);

  @override
  Future<FrontendCompileResult> compile(String entry) async {
    calls.add('compile');
    File(outputDill)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('baseline');
    return FrontendCompileResult(
      outputPath: outputDill,
      errorCount: 0,
      diagnostics: const [],
      addedSources: [Uri.parse(entry)],
      removedSources: const [],
    );
  }

  @override
  Future<FrontendCompileResult> recompile(
    String entry,
    List<Uri> invalidatedFiles,
  ) async {
    calls.add('recompile');
    return compile(entry);
  }

  @override
  Future<void> accept() async => calls.add('accept');
  @override
  Future<void> reject() async => calls.add('reject');
  @override
  Future<void> reset() async => calls.add('reset');
  @override
  Future<void> quit() async => calls.add('quit');
  @override
  Future<void> close() async => calls.add('close');
}

final class _AttachFakeVmClient implements VmServiceClientHandle {
  late final StreamController<DebugLogEntry> logsController =
      StreamController<DebugLogEntry>.broadcast(
        onListen: () {
          if (!logsSubscribed.isCompleted) logsSubscribed.complete();
        },
      );
  final doneController = StreamController<void>.broadcast();
  final Completer<void> _doneCompleter = Completer<void>();
  final logsSubscribed = Completer<void>();
  final List<String> reloadedPaths = [];
  final Completer<void> reloadCompleted = Completer<void>();

  @override
  Stream<DebugLogEntry> get logs => logsController.stream;
  @override
  Stream<void> get onDone => doneController.stream;
  @override
  Future<void> get done => _doneCompleter.future;
  @override
  bool get isClosed => _doneCompleter.isCompleted;
  @override
  bool get isViaDds => false;
  @override
  VmServiceUri? get ddsHandoffUri => null;
  @override
  Future<String?> findMainIsolateId() async => 'isolates/main';
  @override
  Future<Uri> createDevFs(String name) async =>
      Uri.parse('file:///dartbrew/tmp/attach01/');
  @override
  Future<void> putDevFsFile(
    String fsName,
    String relativePath,
    List<int> bytes,
  ) async {}
  @override
  Future<void> deleteDevFs(String name) async {}
  @override
  Future<HotReloadOutcome> reloadKernel(
    String isolateId,
    String kernelPath, {
    bool force = false,
  }) async {
    reloadedPaths.add(kernelPath);
    if (!reloadCompleted.isCompleted) reloadCompleted.complete();
    return const HotReloadSucceeded();
  }

  @override
  Future<void> hotRestart(String kernelPath) async {}
  @override
  Future<void> requestExit() async {}
  @override
  Future<void> dispose() async {
    if (!_doneCompleter.isCompleted) _doneCompleter.complete();
    await logsController.close();
    await doneController.close();
  }
}

final class _AttachFakeTerminal implements TerminalControllerHandle {
  final controller = StreamController<TerminalAction>.broadcast();
  @override
  Stream<TerminalAction> get actions => controller.stream;
  @override
  Future<void> dispose() => controller.close();
}

final class _AttachFakeProcess implements Process {
  final List<String> args;
  final _stdout = StreamController<List<int>>();
  final _stderr = StreamController<List<int>>();
  final _exit = Completer<int>();
  _AttachFakeProcess(this.args);
  @override
  int get pid => 5151;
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
    if (!_exit.isCompleted) {
      unawaited(_stdout.close());
      unawaited(_stderr.close());
      _exit.complete(0);
    }
    return true;
  }
}

void main() {
  group('logs command', () {
    test('missing --link throws UsageException (exit 64)', () async {
      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(logsCommand(out: StringBuffer(), err: StringBuffer()));
      await expectLater(runner.run(['logs']), throwsA(isA<UsageException>()));
    });

    test('rejects -d azahar', () async {
      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(logsCommand(out: StringBuffer(), err: StringBuffer()));
      await expectLater(
        runner.run(['logs', '--link', '-d', 'azahar']),
        throwsA(isA<UsageException>()),
      );
    });

    test(
      'formats records, supports --last, and sanitizes ANSI on TTY',
      () async {
        final out = StringBuffer();
        final err = StringBuffer();
        final runner = CommandRunner<int>('dartbrew', '')
          ..addCommand(
            logsCommand(
              readLog: (_) async => _sampleRuntimeLog(),
              isTty: () => true,
              out: out,
              err: err,
            ),
          );
        final code = await runner.run([
          'logs',
          '--link',
          '-d',
          '127.0.0.1',
          '--last',
          '--timestamps',
        ]);
        expect(code, 0);
        final text = out.toString();
        expect(text, isNot(contains('first run line')));
        expect(text, contains('hello red world'));
        expect(text, isNot(contains('\x1B[31m')));
        expect(text, isNot(contains('secretTok')));
        expect(text, contains('terminal'));
      },
    );

    test(
      'rejects positional arguments and --raw with --last/--timestamps',
      () async {
        final runner = CommandRunner<int>('dartbrew', '')
          ..addCommand(logsCommand(out: StringBuffer(), err: StringBuffer()));
        await expectLater(
          runner.run(['logs', '--link', 'extra']),
          throwsA(isA<UsageException>()),
        );
        await expectLater(
          runner.run(['logs', '--link', '--raw', '--last']),
          throwsA(isA<UsageException>()),
        );
        await expectLater(
          runner.run(['logs', '--link', '--raw', '--timestamps']),
          throwsA(isA<UsageException>()),
        );
      },
    );

    test('--raw preserves ANSI when non-TTY and strips ANSI on TTY', () async {
      final rawOut = StringBuffer();
      final nonTtyRunner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          logsCommand(
            readLog: (_) async => _sampleRuntimeLog(),
            isTty: () => false,
            out: rawOut,
            err: StringBuffer(),
          ),
        );
      expect(
        await nonTtyRunner.run(['logs', '--link', '-d', '127.0.0.1', '--raw']),
        0,
      );
      expect(rawOut.toString(), contains('\x1B[31mred\x1B[0m'));
      expect(rawOut.toString(), contains('noise ignored'));

      final ttyOut = StringBuffer();
      final ttyRunner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          logsCommand(
            readLog: (_) async => _sampleRuntimeLog(),
            isTty: () => true,
            out: ttyOut,
            err: StringBuffer(),
          ),
        );
      expect(
        await ttyRunner.run(['logs', '--link', '-d', '127.0.0.1', '--raw']),
        0,
      );
      expect(ttyOut.toString(), isNot(contains('\x1B[31m')));
      expect(ttyOut.toString(), contains('boot red noise ignored'));
    });
  });

  group('attach command', () {
    test('rejects missing --uri and missing auth token', () async {
      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(attachCommand(out: StringBuffer(), err: StringBuffer()));
      await expectLater(runner.run(['attach']), throwsA(isA<UsageException>()));
      await expectLater(
        runner.run(['attach', '--uri', 'http://127.0.0.1:8181/']),
        throwsA(isA<UsageException>()),
      );
    });

    test(
      'accepts non-private host, streams logs, runs baseline compile, and reloads',
      () async {
        final sdk = ctrBuildSdk();
        final dir = testFolder('attach-cmd-');
        File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync('name: app\n');
        final entry = File(p.join(dir.path, 'bin', 'main.dart'))
          ..createSync(recursive: true)
          ..writeAsStringSync('void main() {}\n');

        final out = StringBuffer();
        final err = StringBuffer();
        final fakeClient = _AttachFakeVmClient();
        final fakeTerminal = _AttachFakeTerminal();
        _AttachFakeFrontend? fakeFrontend;
        VmServiceUri? seenUri;
        final connected = Completer<void>();

        final session = HotReloadSession(
          out: out,
          err: err,
          isTty: false,
          startFrontend:
              ({
                required NativeSdk sdk,
                required String outputDill,
                File? packageConfig,
                BuildOptions options = const BuildOptions(),
                String? nativeAssets,
                String? workingDirectory,
                Map<String, String>? environment,
                ProcessStarter start = startProcess,
              }) async {
                fakeFrontend = _AttachFakeFrontend(outputDill);
                return fakeFrontend!;
              },
          connectVmService: (uri) async {
            seenUri = uri;
            if (!connected.isCompleted) connected.complete();
            return fakeClient;
          },
          inspectKernel:
              (
                NativeSdk _, {
                required String kernelPath,
                String? writeNativeSymbols,
                Map<String, String>? environment,
                ProcessStarter start = startProcess,
              }) async {},
          createTerminal: () => fakeTerminal,
        );

        final runner = CommandRunner<int>('dartbrew', '')
          ..addCommand(
            attachCommand(
              hotReloadSession: session,
              isTty: () => false,
              out: out,
              err: err,
            ),
          );

        final runFuture = runner.run([
          'attach',
          '--sdk',
          sdk.root.path,
          '--uri',
          'http://203.0.113.10:8181/myToken123/',
          entry.path,
        ]);

        await connected.future;
        await fakeClient.logsSubscribed.future;
        fakeClient.logsController.add(
          const DebugLogEntry(loggerName: 'live', message: 'attached log'),
        );
        fakeTerminal.controller.add(TerminalAction.hotReload);
        await fakeClient.reloadCompleted.future;
        fakeTerminal.controller.add(TerminalAction.quit);

        expect(await runFuture, 0);
        expect(seenUri!.httpUri.host, '203.0.113.10');
        expect(out.toString(), contains('[live] attached log'));
        expect(fakeFrontend!.calls.take(2).toList(), ['compile', 'accept']);
        expect(fakeClient.reloadedPaths, [
          '/dartbrew/tmp/attach01/reload_1.dill',
        ]);
      },
    );

    test('accepts explicit port 80, catches FrontendSessionException, and '
        'sanitizes stderr on error TTY', () async {
      final sdk = ctrBuildSdk();
      final dir = testFolder('attach-port80-');
      File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync('name: app\n');
      final entry = File(p.join(dir.path, 'bin', 'main.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('void main() {}\n');

      final out = StringBuffer();
      final err = StringBuffer();
      final fakeClient = _AttachFakeVmClient();
      final fakeTerminal = _AttachFakeTerminal();
      VmServiceUri? seenUri;
      final session = HotReloadSession(
        out: out,
        err: err,
        isTty: false,
        isErrorTty: true,
        startFrontend:
            ({
              required NativeSdk sdk,
              required String outputDill,
              File? packageConfig,
              BuildOptions options = const BuildOptions(),
              String? nativeAssets,
              String? workingDirectory,
              Map<String, String>? environment,
              ProcessStarter start = startProcess,
            }) async => throw const FrontendSessionException(
              'frontend \x1B[31mboom\x1B[0m',
              exitCode: 7,
              stderr: '\x1B[33mdetail\x1B[0m',
            ),
        connectVmService: (uri) async {
          seenUri = uri;
          return fakeClient;
        },
        createTerminal: () => fakeTerminal,
      );

      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          attachCommand(
            hotReloadSession: session,
            isTty: () => false,
            isErrorTty: () => true,
            out: out,
            err: err,
          ),
        );

      final code = await runner.run([
        'attach',
        '--sdk',
        sdk.root.path,
        '--uri',
        'http://203.0.113.10:80/myToken80/',
        entry.path,
      ]);
      expect(code, 7);
      expect(seenUri!.port, 80);
      expect(seenUri!.displayHttpUri, 'http://203.0.113.10:80/myToken80/');
      expect(err.toString(), contains('frontend boom'));
      expect(err.toString(), contains('detail'));
      expect(err.toString(), isNot(contains('\x1B[')));
      expect(err.toString(), isNot(contains('myToken80')));
    });

    test('redacts auth token when --uri validation fails', () async {
      const secret = 'superSecretAttachToken';
      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(attachCommand(out: StringBuffer(), err: StringBuffer()));
      await expectLater(
        runner.run(['attach', '--uri', 'http://127.0.0.1:8181/$secret/?bad=1']),
        throwsA(
          isA<UsageException>().having(
            (error) => error.message,
            'message',
            isNot(contains(secret)),
          ),
        ),
      );
    });

    test('log-only attach passes --sdk lazily so d opens DevTools', () async {
      final sdk = ctrBuildSdk();
      final out = StringBuffer();
      final err = StringBuffer();
      final fakeClient = _AttachFakeVmClient();
      final fakeTerminal = _AttachFakeTerminal();
      final spawned = <_AttachFakeProcess>[];
      final devToolsStarted = Completer<void>();
      final devTools = DevToolsSession(
        gracePeriod: const Duration(milliseconds: 50),
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              final proc = _AttachFakeProcess(args);
              spawned.add(proc);
              if (!devToolsStarted.isCompleted) devToolsStarted.complete();
              return proc;
            },
      );
      addTearDown(devTools.dispose);

      final session = HotReloadSession(
        out: out,
        err: err,
        isTty: false,
        devTools: devTools,
        connectVmService: (_) async => fakeClient,
        createTerminal: () => fakeTerminal,
      );

      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          attachCommand(
            hotReloadSession: session,
            isTty: () => false,
            out: out,
            err: err,
          ),
        );

      final runFuture = runner.run([
        'attach',
        '--sdk',
        sdk.root.path,
        '--uri',
        'http://127.0.0.1:8181/logOnlyTok/',
      ]);

      await fakeClient.logsSubscribed.future;
      fakeTerminal.controller.add(TerminalAction.openDevTools);
      await devToolsStarted.future;
      expect(spawned, hasLength(1));
      expect(spawned.single.args, [
        'devtools',
        'http://127.0.0.1:8181/logOnlyTok/',
      ]);
      fakeTerminal.controller.add(TerminalAction.quit);
      expect(await runFuture, 0);
      // Caller-supplied DevToolsSession is not disposed by HotReloadSession.
      expect(devTools.isRunning, isTrue);
    });

    test('accepts https/wss URI with valid --tls-fingerprint and rejects '
        'missing or invalid --tls-fingerprint', () async {
      final pin = TlsSession.generate().fingerprintSha256;
      final out = StringBuffer();
      final err = StringBuffer();
      final fakeClient = _AttachFakeVmClient();
      final fakeTerminal = _AttachFakeTerminal();
      VmServiceUri? seenUri;
      final connected = Completer<void>();

      final session = HotReloadSession(
        out: out,
        err: err,
        isTty: false,
        connectVmService: (uri) async {
          seenUri = uri;
          if (!connected.isCompleted) connected.complete();
          return fakeClient;
        },
        createTerminal: () => fakeTerminal,
      );

      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          attachCommand(
            hotReloadSession: session,
            isTty: () => false,
            out: out,
            err: err,
          ),
        );

      await expectLater(
        runner.run(['attach', '--uri', 'https://127.0.0.1:8181/secTok/']),
        throwsA(isA<UsageException>()),
      );
      await expectLater(
        runner.run([
          'attach',
          '--uri',
          'https://127.0.0.1:8181/secTok/',
          '--tls-fingerprint',
          pin.toUpperCase(),
        ]),
        throwsA(isA<UsageException>()),
      );
      await expectLater(
        runner.run([
          'attach',
          '--uri',
          'http://127.0.0.1:8181/secTok/',
          '--tls-fingerprint',
          pin,
        ]),
        throwsA(isA<UsageException>()),
      );

      final runFuture = runner.run([
        'attach',
        '--uri',
        'wss://127.0.0.1:8181/secTok/ws',
        '--tls-fingerprint',
        pin,
      ]);
      await connected.future;
      await fakeClient.logsSubscribed.future;
      fakeTerminal.controller.add(TerminalAction.quit);
      expect(await runFuture, 0);
      expect(seenUri!.isSecure, isTrue);
      expect(seenUri!.tlsFingerprint, pin);
      expect(out.toString(), contains('VM Service TLS SHA-256: $pin'));
    });
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartbrew/sdk_manifest.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:dartbrew/src/targets/ctr/build_options.dart';
import 'package:dartbrew/src/targets/ctr/frontend_session.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/ctr_build_stubs.dart';
import '../../support/test_folder.dart';

final class _FakeProcess implements Process {
  final StreamController<List<int>> stdoutController =
      StreamController<List<int>>();
  final StreamController<List<int>> stderrController =
      StreamController<List<int>>();
  final StreamController<List<int>> stdinController =
      StreamController<List<int>>();
  final Completer<int> _exitCode = Completer<int>();
  late final IOSink _stdinSink = IOSink(_ForwardingConsumer(stdinController));
  bool killed = false;
  bool ignoreSigterm = false;
  final List<ProcessSignal> killSignals = [];
  ProcessSignal? lastKillSignal;

  @override
  Stream<List<int>> get stdout => stdoutController.stream;

  @override
  Stream<List<int>> get stderr => stderrController.stream;

  @override
  IOSink get stdin => _stdinSink;

  @override
  Future<int> get exitCode => _exitCode.future;

  @override
  int get pid => 12345;

  void emitStdout(String text) {
    if (!stdoutController.isClosed) {
      stdoutController.add(utf8.encode(text));
    }
  }

  void emitStderr(String text) {
    if (!stderrController.isClosed) {
      stderrController.add(utf8.encode(text));
    }
  }

  void finish(int code) {
    if (!stdoutController.isClosed) unawaited(stdoutController.close());
    if (!stderrController.isClosed) unawaited(stderrController.close());
    if (!_exitCode.isCompleted) _exitCode.complete(code);
  }

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    lastKillSignal = signal;
    killSignals.add(signal);
    if (ignoreSigterm && signal == ProcessSignal.sigterm) {
      return true;
    }
    finish(-1);
    return true;
  }
}

final class _ThrowingStdinConsumer implements StreamConsumer<List<int>> {
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await stream.drain<void>();
    throw const SocketException('Broken pipe');
  }

  @override
  Future<void> close() async {}
}

final class _BrokenPipeProcess extends _FakeProcess {
  late final IOSink _throwingSink = IOSink(_ThrowingStdinConsumer());

  @override
  IOSink get stdin => _throwingSink;
}

final class _ForwardingConsumer implements StreamConsumer<List<int>> {
  final StreamController<List<int>> _controller;

  _ForwardingConsumer(this._controller);

  @override
  Future<void> addStream(Stream<List<int>> stream) =>
      _controller.addStream(stream);

  @override
  Future<void> close() async {
    if (!_controller.isClosed) await _controller.close();
  }
}

Future<NativeSdk> _loadFakeSdk() async {
  final fake = ctrBuildSdk();
  return NativeSdk.load(fake.root.path);
}

Future<NativeSdk> _loadRealToolSdk(
  String kernelPath,
  String platformPath,
) async {
  final root = testFolder('real-frontend-sdk-');
  const kernelRel = 'bin/ctr-kernel';
  const platformRel = 'runtime/platform.dill';
  const dartRel = 'bin/dart';
  const snapshotRel = 'bin/snapshot';
  for (final rel in [kernelRel, platformRel, dartRel, snapshotRel]) {
    final target = File(p.joinAll([root.path, ...rel.split('/')]));
    target.parent.createSync(recursive: true);
    if (rel == kernelRel) {
      File(kernelPath).copySync(target.path);
    } else if (rel == platformRel) {
      File(platformPath).copySync(target.path);
    } else {
      target.writeAsStringSync('stub');
    }
  }
  final files = <String, String>{};
  for (final rel in [kernelRel, platformRel, dartRel, snapshotRel]) {
    final resolved = File(p.joinAll([root.path, ...rel.split('/')]));
    files[rel] = sha256.convert(resolved.readAsBytesSync()).toString();
  }
  final manifest = SdkManifest(
    host: currentHost(),
    tools: {
      SdkTool.kernel: kernelRel,
      SdkTool.dart: dartRel,
      SdkTool.snapshot: snapshotRel,
    },
    runtime: const SdkRuntime(
      sdkHead: 'deadbeef',
      platform: platformRel,
      aot: RuntimeMode(compatibility: 'ctr-aot-1'),
      jit: RuntimeMode(compatibility: 'ctr-jit-1'),
      snapshotHash: 'abc',
      compilePlan: 'runtime/compile.json',
      nativeSrc: 'runtime/src',
      linkTemplate: [],
      devkitPro: DevkitProVersions(devkitARM: 'r68', libctru: '2.7.1'),
    ),
    files: files,
  );
  File(
    p.join(root.path, 'sdk.json'),
  ).writeAsStringSync(jsonEncode(manifest.toJson()));
  return NativeSdk.load(root.path, quick: true);
}

void main() {
  group('CtrFrontendSession', () {
    test(
      'passes verified --frontend-server flags with sdk-root, platform, no-link-platform, and options',
      () async {
        final sdk = await _loadFakeSdk();
        final work = testFolder('frontend-args-');
        final packages = File(p.join(work.path, 'package_config.json'))
          ..writeAsStringSync('{}');
        final output = p.join(work.path, 'app.dill');
        final nativeAssets = p.join(work.path, 'native_assets.yaml');
        String? spawnedExe;
        List<String>? spawnedArgs;
        final fake = _FakeProcess();

        final session = await CtrFrontendSession.start(
          sdk,
          outputDill: output,
          packageConfig: packages,
          nativeAssets: nativeAssets,
          options: const BuildOptions(
            enableAsserts: true,
            defines: {'ENV': 'test'},
            experiments: ['records'],
            verbosity: 'warning',
          ),
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) async {
                spawnedExe = exe;
                spawnedArgs = args;
                return fake;
              },
        );

        final platformPath = sdk.asset(sdk.manifest.runtime.platform);
        expect(spawnedExe, sdk.tool('kernel'));
        expect(
          spawnedArgs,
          containsAllInOrder([
            '--frontend-server',
            '--incremental',
            '--target=ctr',
            '--sdk-root=${p.dirname(platformPath)}',
            '--platform=${p.basename(platformPath)}',
            '--no-link-platform',
            '--output-dill=$output',
            '--packages=${packages.path}',
            '--enable-asserts',
            '--enable-experiment=records',
            '--verbosity=warning',
            '--native-assets=$nativeAssets',
            '-DENV=test',
          ]),
        );

        await session.close();
        expect(fake.killed, isTrue);
      },
    );

    test(
      'handles compile, accept, diagnostics with reject recovery, recompile, reset, and quit',
      () async {
        final sdk = await _loadFakeSdk();
        final work = testFolder('frontend-lifecycle-');
        final entry = p.join(work.path, 'main.dart');
        final output = p.join(work.path, 'app.dill');
        final fake = _FakeProcess();
        final commands = <String>[];
        final lines = fake.stdinController.stream
            .transform(utf8.decoder)
            .transform(const LineSplitter());
        var recompileLinesRemaining = 0;
        String? recompileKey;
        var compileCount = 0;

        final sub = lines.listen((line) {
          commands.add(line);
          if (recompileLinesRemaining > 0) {
            if (line == recompileKey) {
              recompileLinesRemaining = 0;
              const boundary = '33333333-3333-4333-8333-333333333333';
              fake.emitStdout(
                'result $boundary\n'
                '$boundary\n'
                '+file:///tmp/main.dart\n'
                '$boundary $output.incremental.dill 0\n',
              );
            }
            return;
          }
          if (line.startsWith('compile ')) {
            compileCount++;
            const boundary = '11111111-1111-4111-8111-111111111111';
            fake.emitStdout(
              'result $boundary\n'
              '$boundary\n'
              '+file:///tmp/main.dart\n'
              '-file:///tmp/old.dart\n'
              '$boundary $output 0\n',
            );
          } else if (line.startsWith('recompile ')) {
            final parts = line.split(' ');
            recompileKey = parts[2];
            recompileLinesRemaining = 1;
            compileCount++;
            if (compileCount == 2) {
              const boundary = '22222222-2222-4222-8222-222222222222';
              fake.emitStdout(
                'result $boundary\n'
                'Error: Undefined name oops.\n'
                '$boundary\n'
                '$boundary $output.incremental.dill 1\n',
              );
              recompileLinesRemaining = 0;
            }
          } else if (line == 'reject') {
            const boundary = '44444444-4444-4444-8444-444444444444';
            fake.emitStdout('result $boundary\n$boundary\n');
          } else if (line == 'quit') {
            fake.finish(0);
          }
        });
        addTearDown(sub.cancel);

        final session = await CtrFrontendSession.start(
          sdk,
          outputDill: output,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) async => fake,
        );

        final initial = await session.compile(entry);
        expect(initial.succeeded, isTrue);
        expect(initial.outputPath, output);
        expect(initial.errorCount, 0);
        expect(initial.addedSources, [Uri.parse('file:///tmp/main.dart')]);
        expect(initial.removedSources, [Uri.parse('file:///tmp/old.dart')]);

        await session.accept();

        final failed = await session.recompile(entry, [Uri.file(entry)]);
        expect(failed.succeeded, isFalse);
        expect(failed.errorCount, 1);
        expect(failed.diagnostics, ['Error: Undefined name oops.']);

        await session.reject();

        final recovered = await session.recompile(entry, [Uri.file(entry)]);
        expect(recovered.succeeded, isTrue);
        expect(recovered.outputPath, '$output.incremental.dill');

        await session.accept();
        await session.reset();
        await session.quit();

        expect(commands.any((c) => c == 'compile $entry'), isTrue);
        expect(commands.contains('accept'), isTrue);
        expect(commands.contains('reject'), isTrue);
        expect(commands.contains('reset'), isTrue);
        expect(commands.contains('quit'), isTrue);
      },
    );

    test(
      'does not confuse diagnostic lines resembling framing with the active UUID',
      () async {
        final sdk = await _loadFakeSdk();
        final work = testFolder('frontend-spoof-');
        final fake = _FakeProcess();
        const activeBoundary = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
        const spoofBoundary = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';

        final sub = fake.stdinController.stream
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
              if (line.startsWith('compile ')) {
                fake.emitStdout(
                  'result $activeBoundary\n'
                  'result $spoofBoundary\n'
                  '$spoofBoundary\n'
                  '$spoofBoundary /tmp/evil.dill 0\n'
                  '$activeBoundary /tmp/not-yet.dill 0\n'
                  '$activeBoundary\n'
                  '+file:///tmp/real.dart\n'
                  '$activeBoundary /tmp/real path/app.dill 0\n',
                );
              }
            });
        addTearDown(sub.cancel);

        final session = await CtrFrontendSession.start(
          sdk,
          outputDill: p.join(work.path, 'app.dill'),
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) async => fake,
        );
        addTearDown(session.close);

        final result = await session.compile(p.join(work.path, 'main.dart'));
        expect(result.outputPath, '/tmp/real path/app.dill');
        expect(result.errorCount, 0);
        expect(result.diagnostics, [
          'result $spoofBoundary',
          spoofBoundary,
          '$spoofBoundary /tmp/evil.dill 0',
          '$activeBoundary /tmp/not-yet.dill 0',
        ]);
        expect(result.addedSources, [Uri.parse('file:///tmp/real.dart')]);
      },
    );

    test('throws StateError on overlapping requests', () async {
      final sdk = await _loadFakeSdk();
      final work = testFolder('frontend-overlap-');
      final fake = _FakeProcess();
      final firstSeen = Completer<void>();

      final sub = fake.stdinController.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('compile ') && !firstSeen.isCompleted) {
              firstSeen.complete();
            }
          });
      addTearDown(sub.cancel);

      final session = await CtrFrontendSession.start(
        sdk,
        outputDill: p.join(work.path, 'app.dill'),
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async => fake,
      );
      addTearDown(session.close);

      final pending = session.compile(p.join(work.path, 'main.dart'));
      await firstSeen.future;

      await expectLater(
        session.compile(p.join(work.path, 'other.dart')),
        throwsStateError,
      );
      await expectLater(session.accept(), throwsStateError);
      await expectLater(session.reject(), throwsStateError);
      await expectLater(session.reset(), throwsStateError);

      const boundary = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
      fake.emitStdout(
        'result $boundary\n$boundary\n$boundary /tmp/app.dill 0\n',
      );
      await pending;
    });

    test(
      'reports FrontendSessionException on unexpected exit and kills on close',
      () async {
        final sdk = await _loadFakeSdk();
        final work = testFolder('frontend-exit-');
        final fake = _FakeProcess();

        final sub = fake.stdinController.stream
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
              if (line.startsWith('compile ')) {
                fake.emitStderr('fatal crash');
                fake.finish(42);
              }
            });
        addTearDown(sub.cancel);

        final session = await CtrFrontendSession.start(
          sdk,
          outputDill: p.join(work.path, 'app.dill'),
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) async => fake,
        );

        await expectLater(
          session.compile(p.join(work.path, 'main.dart')),
          throwsA(
            isA<FrontendSessionException>()
                .having((e) => e.exitCode, 'exitCode', 42)
                .having((e) => e.stderr, 'stderr', contains('fatal crash')),
          ),
        );

        await session.close();
        expect(fake.killed, isFalse);
      },
    );

    test('enforces bounded stdout buffer cap', () async {
      final sdk = await _loadFakeSdk();
      final work = testFolder('frontend-cap-');
      final fake = _FakeProcess();

      final sub = fake.stdinController.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('compile ')) {
              fake.emitStdout('result 11111111-1111-4111-8111-111111111111\n');
              fake.emitStdout('X' * 512);
            }
          });
      addTearDown(sub.cancel);

      final session = await CtrFrontendSession.start(
        sdk,
        outputDill: p.join(work.path, 'app.dill'),
        maxLineBytes: 128,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async => fake,
      );
      addTearDown(session.close);

      await expectLater(
        session.compile(p.join(work.path, 'main.dart')),
        throwsA(
          isA<FrontendSessionException>().having(
            (e) => e.message,
            'message',
            contains('maximum length'),
          ),
        ),
      );
      expect(fake.killed, isTrue);
    });

    test(
      'close unblocks in-flight nextLine and escalates SIGTERM to SIGKILL',
      () async {
        final sdk = await _loadFakeSdk();
        final work = testFolder('frontend-sigkill-');
        final fake = _FakeProcess()..ignoreSigterm = true;
        final compileReceived = Completer<void>();
        final sub = fake.stdinController.stream
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
              if (line.startsWith('compile ') && !compileReceived.isCompleted) {
                compileReceived.complete();
              }
            });
        addTearDown(sub.cancel);
        final session = await CtrFrontendSession.start(
          sdk,
          outputDill: p.join(work.path, 'app.dill'),
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) async => fake,
        );

        final compileFuture = session.compile(p.join(work.path, 'main.dart'));
        await compileReceived.future;
        await session.close().timeout(const Duration(seconds: 5));
        await expectLater(
          compileFuture.timeout(const Duration(seconds: 5)),
          throwsA(isA<FrontendSessionException>()),
        );
        expect(
          fake.killSignals,
          containsAllInOrder([ProcessSignal.sigterm, ProcessSignal.sigkill]),
        );
      },
    );

    test(
      'stdin broken pipe reports FrontendSessionException cleanly',
      () async {
        final sdk = await _loadFakeSdk();
        final work = testFolder('frontend-epipe-');
        final fake = _BrokenPipeProcess();
        final session = await CtrFrontendSession.start(
          sdk,
          outputDill: p.join(work.path, 'app.dill'),
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) async => fake,
        );

        await expectLater(
          session.compile(p.join(work.path, 'main.dart')),
          throwsA(isA<FrontendSessionException>()),
        );
        expect(fake.killed, isTrue);
      },
    );

    test('framing error auto-closes session while FormatException in '
        '_validateToken keeps session usable', () async {
      final sdk = await _loadFakeSdk();
      final work = testFolder('frontend-framing-');
      final fakeOk = _FakeProcess();
      const boundary = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';
      final sub = fakeOk.stdinController.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('compile ')) {
              fakeOk.emitStdout(
                'result $boundary\n$boundary\n$boundary /tmp/ok.dill 0\n',
              );
            }
          });
      addTearDown(sub.cancel);

      final usableSession = await CtrFrontendSession.start(
        sdk,
        outputDill: p.join(work.path, 'app.dill'),
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async => fakeOk,
      );
      addTearDown(usableSession.close);

      await expectLater(
        usableSession.compile('bad\nentry'),
        throwsFormatException,
      );
      final recovered = await usableSession.compile(
        p.join(work.path, 'main.dart'),
      );
      expect(recovered.succeeded, isTrue);

      final fakeBad = _FakeProcess();
      final badSub = fakeBad.stdinController.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('compile ')) {
              fakeBad.emitStdout('not-a-result-header\n');
            }
          });
      addTearDown(badSub.cancel);

      final badSession = await CtrFrontendSession.start(
        sdk,
        outputDill: p.join(work.path, 'app.dill'),
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async => fakeBad,
      );
      await expectLater(
        badSession.compile(p.join(work.path, 'main.dart')),
        throwsA(isA<FrontendSessionException>()),
      );
      expect(fakeBad.killed, isTrue);
      await expectLater(
        badSession.compile(p.join(work.path, 'main.dart')),
        throwsStateError,
      );
    });

    test(
      'inspectKernel invokes ctr-kernel with --inspect-kernel and --platform',
      () async {
        final sdk = await _loadFakeSdk();
        final work = testFolder('inspect-kernel-');
        String? spawnedExe;
        List<String>? spawnedArgs;
        final fake = _FakeProcess();
        final kernelPath = p.join(work.path, 'app.dill');
        final symbolsPath = p.join(work.path, 'symbols.json');

        final future = inspectKernel(
          sdk,
          kernelPath: kernelPath,
          writeNativeSymbols: symbolsPath,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) async {
                spawnedExe = exe;
                spawnedArgs = args;
                fake.finish(0);
                return fake;
              },
        );
        await future;

        expect(spawnedExe, sdk.tool('kernel'));
        expect(spawnedArgs, [
          '--inspect-kernel=$kernelPath',
          '--platform=${sdk.asset(sdk.manifest.runtime.platform)}',
          '--write-native-symbols=$symbolsPath',
        ]);
      },
    );

    test(
      'live ctr-kernel --frontend-server and --inspect-kernel round-trip',
      () async {
        final kernelPath = Platform.environment['CTR_TEST_KERNEL'];
        final platformPath = Platform.environment['CTR_TEST_PLATFORM'];
        if (kernelPath == null || platformPath == null) {
          return;
        }
        final sdk = await _loadRealToolSdk(kernelPath, platformPath);
        final work = testFolder('frontend-live-');
        final entry = File(p.join(work.path, 'main.dart'))
          ..writeAsStringSync('void main() { print(42); }\n');
        final output = p.join(work.path, 'app.dill');
        final symbols = File(p.join(work.path, 'symbols.json'));

        final session = await CtrFrontendSession.start(sdk, outputDill: output);
        try {
          final first = await session.compile(entry.path);
          expect(first.succeeded, isTrue, reason: first.diagnostics.join('\n'));
          expect(File(first.outputPath).existsSync(), isTrue);
          await session.accept();

          await inspectKernel(
            sdk,
            kernelPath: first.outputPath,
            writeNativeSymbols: symbols.path,
          );
          expect(symbols.existsSync(), isTrue);

          entry.writeAsStringSync('void main() { oops }\n');
          final broken = await session.recompile(entry.path, [
            Uri.file(entry.path),
          ]);
          expect(broken.succeeded, isFalse);
          expect(broken.errorCount, greaterThan(0));
          expect(broken.diagnostics, isNotEmpty);

          await session.reject();

          entry.writeAsStringSync('void main() { print(99); }\n');
          final fixed = await session.recompile(entry.path, [
            Uri.file(entry.path),
          ]);
          expect(fixed.succeeded, isTrue, reason: fixed.diagnostics.join('\n'));
          await session.accept();

          entry.writeAsStringSync('void main() { print("restart_marker"); }\n');
          await session.reset();
          final restarted = await session.recompile(entry.path, [
            Uri.file(entry.path),
          ]);
          expect(
            restarted.succeeded,
            isTrue,
            reason: restarted.diagnostics.join('\n'),
          );
          expect(restarted.outputPath, output);
          expect(
            File(restarted.outputPath).readAsBytesSync().toString(),
            isNotEmpty,
          );
          expect(
            latin1.decode(File(restarted.outputPath).readAsBytesSync()),
            contains('restart_marker'),
          );
          await session.accept();
          await session.quit();
        } finally {
          await session.close();
        }
      },
      skip:
          Platform.environment['CTR_TEST_KERNEL'] == null ||
              Platform.environment['CTR_TEST_PLATFORM'] == null
          ? 'Set CTR_TEST_KERNEL and CTR_TEST_PLATFORM to run live integration test.'
          : false,
    );
  });
}
